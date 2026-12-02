// SourcePlayer.swift
// Plays one NDI source: an NDIReceiver feeds a JitterBuffer, and an
// AVAudioSourceNode on the output engine's mixer pulls from it. Several
// players can run at once (one per source), each with its own volume.
//
// Threads:
//   - receive queue (NDIReceiver.onAudio): channel-map to stereo, write to
//     the current jitter buffer, track the peak level
//   - render thread (AVAudioSourceNode): JitterBuffer.render (priming,
//     drift correction, resync), never allocates
//   - main actor: lifecycle, node (re)building, volume, buffer latency
//
// Each node runs at the source's own sample rate (the mixer converts to the
// output device's rate) and owns a jitter buffer at that rate. When a source
// changes rate (e.g. Sendit switching inputs), a new node + buffer pair
// replaces the old one.

import Foundation
import AVFoundation
import os
import SharedKit

final class SourcePlayer: @unchecked Sendable {
    let source: NDISource

    /// Main actor. Called when the connection to the source changes.
    var onConnectionChange: (@MainActor (Bool) -> Void)?

    private let receiver: NDIReceiver

    private struct State {
        /// Buffer the producer writes to; matches the current node's rate.
        var buffer: JitterBuffer?
        /// Rate a rebuild has been requested for.
        var pendingRate: Double?
        var targetLatency: Double
        var peak: Float = 0
        var lastStatsLog = Date()
    }
    private let state: OSAllocatedUnfairLock<State>

    // Main actor.
    @MainActor private var node: AVAudioSourceNode?
    @MainActor private weak var output: AudioOutputEngine?
    @MainActor private var volume: Float = 1

    init(source: NDISource, targetLatency: Double) {
        self.source = source
        self.receiver = NDIReceiver(source: source, receiverName: "Monitorit")
        self.state = OSAllocatedUnfairLock(initialState: State(targetLatency: targetLatency))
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
        state.withLock { s in
            s.buffer = nil
            s.pendingRate = nil
            s.peak = 0
        }
    }

    @MainActor
    func setVolume(_ volume: Float) {
        self.volume = volume
        node?.volume = volume
    }

    /// Buffering aimed for (seconds). Applies at once (brief re-prime).
    @MainActor
    func setTargetLatency(_ latency: Double) {
        let buffer = state.withLock { s -> JitterBuffer? in
            s.targetLatency = latency
            return s.buffer
        }
        buffer?.targetLatency = latency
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
        guard let node, let rate = state.withLock({ $0.buffer?.sampleRate }) else { return }
        output.attach(node, format: Self.format(rate: rate))
        node.volume = volume
    }

    // MARK: Receive queue

    private func receive(_ audio: NDIAudioBuffer) {
        let rate = audio.sampleRate
        let (buffer, needsRebuild) = state.withLock { s -> (JitterBuffer?, Bool) in
            if let buffer = s.buffer, buffer.sampleRate == rate { return (buffer, false) }
            if s.pendingRate == rate { return (nil, false) }
            s.pendingRate = rate
            return (nil, true)
        }
        if needsRebuild {
            Task { @MainActor [weak self] in self?.rebuildNode(rate: rate) }
        }
        guard let buffer else { return }

        // Map to stereo: mono goes to both sides, extra channels are ignored.
        let frames = audio.frameCount
        var peak: Float = 0
        audio.samples.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress else { return }
            let left = base
            let right = audio.channels > 1 ? base + frames : base
            for i in 0..<frames {
                peak = max(peak, abs(left[i]), abs(right[i]))
            }
            buffer.write(left: left, right: right, frames: frames)
        }
        let bufferPeak = peak
        state.withLock { $0.peak = max($0.peak, bufferPeak) }
        #if DEBUG
        logStatsIfDue(buffer)
        #endif
    }

    #if DEBUG
    /// Debug builds: every 5 s, log fill, playback rate and corrections
    /// (from the receive queue, never the render thread).
    private func logStatsIfDue(_ buffer: JitterBuffer) {
        let due = state.withLock { s -> Bool in
            guard Date().timeIntervalSince(s.lastStatsLog) >= 5 else { return false }
            s.lastStatsLog = Date()
            return true
        }
        guard due else { return }
        let stats = buffer.takeStatistics()
        let ppm = (stats.rate - 1) * 1_000_000
        NSLog("[monitorit] '\(source.name)' buffer \(String(format: "%.1f", stats.fill * 1000)) ms, rate \(String(format: "%+.0f", ppm)) ppm, underruns \(stats.underruns), resyncs \(stats.resyncs)")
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
        let latency = state.withLock { $0.targetLatency }
        let buffer = JitterBuffer(sampleRate: rate, targetLatency: latency, capacity: 1 << 18)
        // The node captures its own buffer, so a later rebuild can't pull a
        // mismatched one from under a render in flight.
        let newNode = AVAudioSourceNode(format: Self.format(rate: rate)) { isSilence, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                isSilence.pointee = true
                return noErr
            }
            if !buffer.render(left: left, right: right, frames: Int(frameCount)) {
                isSilence.pointee = true
            }
            return noErr
        }
        output.attach(newNode, format: Self.format(rate: rate))
        newNode.volume = volume
        node = newNode
        state.withLock { s in
            s.buffer = buffer
            s.pendingRate = nil
        }
        NSLog("[monitorit] playing '\(source.name)' at \(Int(rate)) Hz")
    }
}
