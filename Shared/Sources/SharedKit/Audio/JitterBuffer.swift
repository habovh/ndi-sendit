// JitterBuffer.swift
// Stereo jitter buffer with clock-drift correction, for playing a network
// stream on a local audio device.
//
// A producer (network receive) writes frames as they arrive; an audio render
// callback pulls exactly what the device needs. The two run on different
// clocks, so on its own the buffer would slowly fill up or drain. This type:
//
//   - primes: outputs silence until `targetLatency` is buffered, and again
//     after an underrun
//   - corrects drift: a PI controller compares the *smoothed* fill (an
//     exponential average over ~1 s, so bursty delivery doesn't matter) with
//     the target and nudges the playback rate by at most ±0.5%. A continuous
//     linear-interpolation resampler applies that rate; its phase carries
//     over between render calls, so rate changes never click
//   - resyncs: if a stall leaves more than 4x the target buffered, it drops
//     back to the target at once rather than slowly catching up
//
// Threading: `write` on one producer thread, `render` on one render thread.
// `render` never allocates or blocks beyond a short unfair lock.

import Foundation
import os

public final class JitterBuffer: @unchecked Sendable {

    public struct Statistics: Equatable, Sendable {
        /// Smoothed fill in seconds.
        public var fill: Double = 0
        /// Current playback rate (1 = nominal; 1.001 = 0.1% fast).
        public var rate: Double = 1
        public var underruns = 0
        public var resyncs = 0
    }

    // Controller tuning. Kp: 100% fill error -> 0.2% rate change.
    // Ki removes the steady-state offset a constant drift would leave.
    static let proportionalGain = 0.002
    static let integralGain = 0.0005           // per second
    static let maxIntegralContribution = 0.004
    static let maxCorrection = 0.005           // ±0.5%
    static let smoothingTime = 1.0             // seconds
    static let resyncFactor = 4

    public let sampleRate: Double
    /// Largest render block handled; bigger requests output silence.
    public let maxRenderFrames: Int

    private let ring: StereoRingBuffer

    private struct Shared {
        var targetLatency: Double
        var resetRequested = false
        var stats = Statistics()
    }
    private let shared: OSAllocatedUnfairLock<Shared>

    // Render-thread state.
    private var priming = true
    private var smoothedFill = 0.0
    private var integral = 0.0
    private var phase = 0.0
    private var previousLeft: Float = 0
    private var previousRight: Float = 0
    private var hasPrevious = false
    private let scratchLeft: UnsafeMutablePointer<Float>
    private let scratchRight: UnsafeMutablePointer<Float>
    private let scratchCapacity: Int

    /// - Parameters:
    ///   - capacity: frames the buffer can hold before dropping the oldest.
    public init(sampleRate: Double, targetLatency: Double, capacity: Int, maxRenderFrames: Int = 8192) {
        self.sampleRate = sampleRate
        self.maxRenderFrames = maxRenderFrames
        self.ring = StereoRingBuffer(capacity: capacity)
        self.shared = OSAllocatedUnfairLock(initialState: Shared(targetLatency: targetLatency))
        // Room for the fastest rate plus the carried-over previous frame.
        scratchCapacity = Int(Double(maxRenderFrames) * (1 + Self.maxCorrection)) + 4
        scratchLeft = .allocate(capacity: scratchCapacity)
        scratchRight = .allocate(capacity: scratchCapacity)
        scratchLeft.initialize(repeating: 0, count: scratchCapacity)
        scratchRight.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        scratchLeft.deallocate()
        scratchRight.deallocate()
    }

    // MARK: Any thread

    /// Buffering aimed for, in seconds. Changing it re-primes the buffer
    /// (a short silence) so the new target applies at once.
    public var targetLatency: Double {
        get { shared.withLock { $0.targetLatency } }
        set {
            shared.withLock {
                $0.targetLatency = newValue
                $0.resetRequested = true
            }
        }
    }

    /// Frames currently buffered (unsmoothed).
    public var fill: Int { ring.fill }

    /// Statistics since the last call; counters reset, gauges don't.
    public func takeStatistics() -> Statistics {
        shared.withLock { s in
            defer {
                s.stats.underruns = 0
                s.stats.resyncs = 0
            }
            return s.stats
        }
    }

    /// Drops everything buffered and re-primes.
    public func reset() {
        ring.reset()
        shared.withLock { $0.resetRequested = true }
    }

    // MARK: Producer

    public func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) {
        ring.write(left: left, right: right, frames: frames)
    }

    // MARK: Render thread

    /// Fills `frames` frames of output. Returns false when the whole block is
    /// silence (priming or underrun), so callers can flag it as silent.
    public func render(left outLeft: UnsafeMutablePointer<Float>, right outRight: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        guard frames > 0 else { return false }
        guard frames <= maxRenderFrames else {
            silence(outLeft, outRight, from: 0, to: frames)
            return false
        }

        let (target, resetRequested) = shared.withLock { s -> (Double, Bool) in
            defer { s.resetRequested = false }
            return (s.targetLatency * sampleRate, s.resetRequested)
        }
        if resetRequested {
            priming = true
        }

        var fill = Double(ring.fill)
        if priming {
            guard fill >= target, fill >= 2 else {
                silence(outLeft, outRight, from: 0, to: frames)
                return false
            }
            priming = false
            smoothedFill = fill
            integral = 0
            phase = 0
            hasPrevious = false
        }

        // Far too much buffered after a stall: jump back to the target.
        if fill > target * Double(Self.resyncFactor) {
            ring.skip(Int(fill - target))
            fill = Double(ring.fill)
            smoothedFill = fill
            integral = 0
            shared.withLock { $0.stats.resyncs += 1 }
        }

        // PI drift controller on the smoothed fill.
        let blockDuration = Double(frames) / sampleRate
        let alpha = min(1, blockDuration / Self.smoothingTime)
        smoothedFill += alpha * (fill - smoothedFill)
        let error = max(-1, min(1, (smoothedFill - target) / max(target, 1)))
        let integralLimit = Self.maxIntegralContribution / Self.integralGain
        integral = max(-integralLimit, min(integralLimit, integral + error * blockDuration))
        let correction = max(-Self.maxCorrection, min(Self.maxCorrection,
            Self.proportionalGain * error + Self.integralGain * integral))
        let rate = 1 + correction

        // Continuous linear interpolation. Index 0 of the scratch buffer is
        // the last frame of the previous block; output i sits at
        // `phase + i * rate` input frames from it.
        if !hasPrevious {
            guard ring.read(left: scratchLeft, right: scratchRight, frames: 1) == 1 else {
                return underrun(outLeft, outRight, frames: frames)
            }
            previousLeft = scratchLeft[0]
            previousRight = scratchRight[0]
            hasPrevious = true
            phase = 0
        }
        let needed = Int((phase + Double(frames - 1) * rate).rounded(.down)) + 1
        scratchLeft[0] = previousLeft
        scratchRight[0] = previousRight
        let got = ring.read(left: scratchLeft + 1, right: scratchRight + 1, frames: needed)
        guard got == needed else {
            return underrun(outLeft, outRight, frames: frames)
        }

        for i in 0..<frames {
            let position = phase + Double(i) * rate
            let index = Int(position)
            let fraction = Float(position - Double(index))
            outLeft[i] = scratchLeft[index] + (scratchLeft[index + 1] - scratchLeft[index]) * fraction
            outRight[i] = scratchRight[index] + (scratchRight[index + 1] - scratchRight[index]) * fraction
        }
        phase = max(0, phase + Double(frames) * rate - Double(needed))
        previousLeft = scratchLeft[needed]
        previousRight = scratchRight[needed]

        shared.withLock { s in
            s.stats.fill = smoothedFill / sampleRate
            s.stats.rate = rate
        }
        return true
    }

    private func underrun(_ outLeft: UnsafeMutablePointer<Float>, _ outRight: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        silence(outLeft, outRight, from: 0, to: frames)
        priming = true
        hasPrevious = false
        shared.withLock { $0.stats.underruns += 1 }
        return false
    }

    private func silence(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from start: Int, to end: Int) {
        guard start < end else { return }
        (left + start).update(repeating: 0, count: end - start)
        (right + start).update(repeating: 0, count: end - start)
    }
}
