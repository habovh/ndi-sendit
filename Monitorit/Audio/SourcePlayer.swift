// SourcePlayer.swift
// Plays one NDI source: an NDIReceiver feeds a jitter buffer, and an
// AVAudioSourceNode on the output engine's mixer pulls from it. Several
// players can run at once (one per source), each with its own volume.
//
// Threads:
//   - receive queue (NDIReceiver.onAudio): channel-map to stereo, write to
//     the ring buffer, track the peak level
//   - render thread (AVAudioSourceNode): read with jitter/drift handling
//   - main actor: lifecycle, node (re)building, volume
//
// The node runs at the source's own sample rate; the mixer converts to the
// output device's rate. When a source changes rate (e.g. Sendit switching
// inputs), the node is rebuilt for the new rate.
//
// Drift: sender and output clocks differ slightly, so the buffer slowly
// fills or drains. Outside a small window around the target fill, playback
// runs 0.2% fast or slow (linear interpolation over each render block,
// ~3.5 cents, inaudible) until it is back near target. After a stall that
// leaves far too much buffered, it jumps straight back to target.

import Foundation
import AVFoundation
import os
import SharedKit

final class SourcePlayer: @unchecked Sendable {
    /// Buffering aimed for, absorbing network jitter (seconds).
    static let targetLatency: Double = 0.060
    /// No correction within ± this window around the target (seconds).
    private static let driftWindow: Double = 0.020
    /// Speed change applied outside the window: 1 frame per this many.
    private static let driftCorrectionDivisor = 500
    /// Largest render block handled without allocating.
    private static let maxRenderFrames = 8192

    let source: NDISource

    /// Main actor. Called when the connection to the source changes.
    var onConnectionChange: (@MainActor (Bool) -> Void)?

    private let receiver: NDIReceiver
    private let ring = StereoRingBuffer(capacity: 1 << 18)   // ~2.7 s at 96 kHz

    private struct State {
        /// Rate the current node plays at; audio at other rates is dropped
        /// until the node has been rebuilt.
        var nodeRate: Double?
        /// Rate a rebuild has been requested for.
        var pendingRate: Double?
        var priming = true
        var peak: Float = 0
        // Playback statistics, logged periodically in debug builds.
        var underruns = 0
        var fastBlocks = 0
        var slowBlocks = 0
        var resyncs = 0
        var lastStatsLog = Date()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    // Render-thread scratch space, allocated once.
    private let scratchLeft = UnsafeMutablePointer<Float>.allocate(capacity: SourcePlayer.maxRenderFrames * 2)
    private let scratchRight = UnsafeMutablePointer<Float>.allocate(capacity: SourcePlayer.maxRenderFrames * 2)

    // Main actor.
    @MainActor private var node: AVAudioSourceNode?
    @MainActor private weak var output: AudioOutputEngine?
    @MainActor private var volume: Float = 1

    init(source: NDISource) {
        self.source = source
        self.receiver = NDIReceiver(source: source, receiverName: "Monitorit")
    }

    deinit {
        scratchLeft.deallocate()
        scratchRight.deallocate()
    }

    // MARK: Lifecycle (main actor)

    @MainActor
    func start(output: AudioOutputEngine, volume: Float) async -> Bool {
        self.output = output
        self.volume = volume
        receiver.onAudio = { [weak self] buffer in
            self?.receive(buffer)
        }
        receiver.onConnectionChange = { [weak self] connected in
            self?.onConnectionChange?(connected)
        }
        return await receiver.start()
    }

    @MainActor
    func stop() async {
        await receiver.stop()
        if let node {
            output?.detach(node)
            self.node = nil
        }
        state.withLock { $0 = State() }
        ring.reset()
    }

    @MainActor
    func setVolume(_ volume: Float) {
        self.volume = volume
        node?.volume = volume
    }

    /// Peak sample level (0…1) since the last call, before volume.
    func takePeak() -> Float {
        state.withLock { s in
            defer { s.peak = 0 }
            return s.peak
        }
    }

    /// Re-attaches the node to a rebuilt engine (e.g. after an output
    /// device change).
    @MainActor
    func reattach(to output: AudioOutputEngine) {
        self.output = output
        guard let node, let rate = state.withLock({ $0.nodeRate }) else { return }
        output.attach(node, format: Self.format(rate: rate))
        node.volume = volume
    }

    // MARK: Receive queue

    private func receive(_ buffer: NDIAudioBuffer) {
        let rate = buffer.sampleRate
        let needsRebuild = state.withLock { s -> Bool in
            if s.nodeRate == rate { return false }
            if s.pendingRate == rate { return false }
            s.pendingRate = rate
            s.priming = true
            return true
        }
        if needsRebuild {
            ring.reset()
            Task { @MainActor [weak self] in self?.rebuildNode(rate: rate) }
        }
        guard state.withLock({ $0.nodeRate == rate }) else { return }

        // Map to stereo: mono goes to both sides, extra channels are ignored.
        let frames = buffer.frameCount
        var peak: Float = 0
        buffer.samples.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress else { return }
            let left = base
            let right = buffer.channels > 1 ? base + frames : base
            for i in 0..<frames {
                peak = max(peak, abs(left[i]), abs(right[i]))
            }
            ring.write(left: left, right: right, frames: frames)
        }
        let bufferPeak = peak
        state.withLock { $0.peak = max($0.peak, bufferPeak) }
        #if DEBUG
        logStatsIfDue(rate: rate)
        #endif
    }

    #if DEBUG
    /// Debug builds: every 5 s, log buffer fill and corrections (from the
    /// receive queue, never the render thread).
    private func logStatsIfDue(rate: Double) {
        let stats = state.withLock { s -> (Int, Int, Int, Int)? in
            guard Date().timeIntervalSince(s.lastStatsLog) >= 5 else { return nil }
            defer {
                s.lastStatsLog = Date()
                s.underruns = 0
                s.fastBlocks = 0
                s.slowBlocks = 0
                s.resyncs = 0
            }
            return (s.underruns, s.fastBlocks, s.slowBlocks, s.resyncs)
        }
        guard let stats else { return }
        let fillMs = Double(ring.fill) / rate * 1000
        NSLog("[monitorit] '\(source.name)' buffer \(String(format: "%.0f", fillMs)) ms, underruns \(stats.0), fast \(stats.1), slow \(stats.2), resyncs \(stats.3)")
    }
    #endif

    // MARK: Node (main actor)

    private static func format(rate: Double) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    }

    @MainActor
    private func rebuildNode(rate: Double) {
        guard state.withLock({ $0.pendingRate == rate }), let output else { return }
        if let node {
            output.detach(node)
        }
        let newNode = AVAudioSourceNode(format: Self.format(rate: rate)) { [weak self] isSilence, _, frameCount, audioBufferList in
            guard let self else {
                isSilence.pointee = true
                return noErr
            }
            return self.render(frameCount: Int(frameCount), audioBufferList: audioBufferList, isSilence: isSilence, rate: rate)
        }
        output.attach(newNode, format: Self.format(rate: rate))
        newNode.volume = volume
        node = newNode
        ring.reset()
        state.withLock { s in
            s.nodeRate = rate
            s.pendingRate = nil
            s.priming = true
        }
        NSLog("[monitorit] playing '\(source.name)' at \(Int(rate)) Hz")
    }

    // MARK: Render thread

    private func render(
        frameCount: Int,
        audioBufferList: UnsafeMutablePointer<AudioBufferList>,
        isSilence: UnsafeMutablePointer<ObjCBool>,
        rate: Double
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard buffers.count >= 2,
              let outLeft = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let outRight = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
            return noErr
        }
        func silence(from start: Int = 0) {
            guard start < frameCount else { return }
            (outLeft + start).update(repeating: 0, count: frameCount - start)
            (outRight + start).update(repeating: 0, count: frameCount - start)
            if start == 0 { isSilence.pointee = true }
        }
        guard frameCount > 0, frameCount <= Self.maxRenderFrames else {
            silence()
            return noErr
        }

        let target = Int(Self.targetLatency * rate)
        let window = Int(Self.driftWindow * rate)
        let fill = ring.fill

        let priming = state.withLock { $0.priming }
        if priming {
            guard fill >= target else {
                silence()
                return noErr
            }
            state.withLock { $0.priming = false }
        }

        // Far too much buffered (after a stall): jump back to target.
        if fill > target * 4 {
            ring.skip(fill - target)
            state.withLock { $0.resyncs += 1 }
        }
        let currentFill = ring.fill
        let correction = max(1, frameCount / Self.driftCorrectionDivisor)
        var wanted = frameCount
        if currentFill > target + window {
            wanted = frameCount + correction          // play slightly fast
            state.withLock { $0.fastBlocks += 1 }
        } else if currentFill < target - window {
            wanted = frameCount - correction          // play slightly slow
            state.withLock { $0.slowBlocks += 1 }
        }

        let got = ring.read(left: scratchLeft, right: scratchRight, frames: wanted)
        if got < wanted {
            // Underrun: play what's there, then silence, and re-prime.
            let copied = min(got, frameCount)
            outLeft.update(from: scratchLeft, count: copied)
            outRight.update(from: scratchRight, count: copied)
            silence(from: copied)
            state.withLock {
                $0.priming = true
                $0.underruns += 1
            }
            return noErr
        }

        if wanted == frameCount {
            outLeft.update(from: scratchLeft, count: frameCount)
            outRight.update(from: scratchRight, count: frameCount)
        } else {
            // Linear interpolation from `wanted` input frames to `frameCount`.
            let step = Double(wanted - 1) / Double(max(frameCount - 1, 1))
            for i in 0..<frameCount {
                let position = Double(i) * step
                let index = Int(position)
                let next = min(index + 1, wanted - 1)
                let fraction = Float(position - Double(index))
                outLeft[i] = scratchLeft[index] + (scratchLeft[next] - scratchLeft[index]) * fraction
                outRight[i] = scratchRight[index] + (scratchRight[next] - scratchRight[index]) * fraction
            }
        }
        return noErr
    }
}
