// NDIReceiver.swift
// Receives the audio of one NDI source (audio-only bandwidth).
//
// NDIlib_recv_capture_v3 blocks, so capture runs as a loop on a dedicated
// serial queue with short waits; stopping sets a flag and waits for the loop
// to exit before the receiver is destroyed. Audio is copied out of the SDK's
// frame immediately (planar Float32) and the frame is freed in the same loop
// iteration, so callers never hold NDI-owned memory.
//
// The receiver keeps trying to reach its source by name: if the source goes
// away and comes back, NDI reconnects on its own. `onConnectionChange`
// reports when that happens.

import Foundation

/// A copy of one received audio frame, planar Float32:
/// `samples[channel * frameCount + frame]`.
public struct NDIAudioBuffer: Sendable {
    public let sampleRate: Double
    public let channels: Int
    public let frameCount: Int
    public let samples: [Float]

    public init(sampleRate: Double, channels: Int, frameCount: Int, samples: [Float]) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameCount = frameCount
        self.samples = samples
    }
}

public final class NDIReceiver: @unchecked Sendable {
    /// Bounds both capture latency for a stop request and polling cadence.
    private static let captureTimeoutMs: UInt32 = 100
    private static let connectionPollInterval: TimeInterval = 0.5

    public let source: NDISource

    /// Called on the receive queue for every audio frame. Set before `start()`.
    public var onAudio: (@Sendable (NDIAudioBuffer) -> Void)?
    /// Called on the main actor when the connection to the source is made or
    /// lost. Set before `start()`.
    public var onConnectionChange: (@MainActor @Sendable (Bool) -> Void)?

    private let lib: NDILibrary
    private let receiverName: String?
    private let queue: DispatchQueue

    private let stateLock = NSLock()
    private var isRunning = false                       // stateLock
    private var isLoopActive = false                    // stateLock
    private var connectionSequence = 0                  // stateLock
    private var loopFinished: CheckedContinuation<Void, Never>?  // stateLock

    // Confined to `queue`.
    private var receiver: OpaquePointer?
    private var droppedFormatLogged = false

    public init(source: NDISource, receiverName: String? = nil, lib: NDILibrary = .shared) {
        self.source = source
        self.receiverName = receiverName
        self.lib = lib
        self.queue = DispatchQueue(
            label: "\(Bundle.main.bundleIdentifier ?? "SharedKit").ndi-receive",
            qos: .userInteractive
        )
    }

    /// Creates the NDI receiver and starts capturing. Returns false when the
    /// runtime can't receive or the receiver couldn't be created.
    public func start() async -> Bool {
        guard lib.isLoaded, lib.supportsReceiving else { return false }
        let alreadyRunning = stateLock.withLock { () -> Bool in
            if isRunning { return true }
            isRunning = true
            return false
        }
        if alreadyRunning { return true }

        let created: Bool = await withCheckedContinuation { continuation in
            queue.async { [self] in
                receiver = lib.createReceiver(source: source, receiverName: receiverName, audioOnly: true)
                continuation.resume(returning: receiver != nil)
            }
        }
        guard created else {
            stateLock.withLock { isRunning = false }
            sharedKitLog("could not create an NDI receiver for '\(source.name)'")
            return false
        }
        stateLock.withLock { isLoopActive = true }
        queue.async { [self] in captureLoop() }
        sharedKitLog("receiving '\(source.name)'")
        return true
    }

    /// Stops capturing and destroys the receiver. Returns once it is gone, so
    /// unloading the NDI runtime afterwards is safe.
    public func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Wait for the capture loop only if it is still running; it may
            // already have exited on its own.
            let mustWait = stateLock.withLock { () -> Bool in
                isRunning = false
                guard isLoopActive else { return false }
                loopFinished = continuation
                return true
            }
            if !mustWait { continuation.resume() }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if let receiver {
                    lib.destroyReceiver(receiver)
                    self.receiver = nil
                    sharedKitLog("stopped receiving '\(source.name)'")
                }
                continuation.resume()
            }
        }
    }

    // MARK: Capture loop (on `queue`)

    private func captureLoop() {
        guard let receiver else { return finishLoop() }
        var lastConnected: Bool?
        var lastPoll = Date.distantPast

        while stateLock.withLock({ isRunning }) {
            var frame = NDIlib_audio_frame_v3_t(sampleRate: 0, channels: 0, samples: 0, data: nil, channelStrideBytes: 0, fourCC: 0)
            let type = lib.captureAudio(receiver, frame: &frame, timeoutMs: Self.captureTimeoutMs)
            if type == NDIlib_frame_type_audio {
                if let buffer = copyAudio(frame) {
                    onAudio?(buffer)
                }
                lib.freeAudio(receiver, frame: &frame)
            }

            let now = Date()
            if now.timeIntervalSince(lastPoll) >= Self.connectionPollInterval {
                lastPoll = now
                let connected = lib.receiverConnectionCount(receiver) > 0
                if connected != lastConnected {
                    lastConnected = connected
                    publishConnection(connected)
                }
            }
        }
        finishLoop()
    }

    private func finishLoop() {
        let continuation = stateLock.withLock { () -> CheckedContinuation<Void, Never>? in
            isLoopActive = false
            defer { loopFinished = nil }
            return loopFinished
        }
        continuation?.resume()
    }

    private func copyAudio(_ frame: NDIlib_audio_frame_v3_t) -> NDIAudioBuffer? {
        let channels = Int(frame.no_channels)
        let frames = Int(frame.no_samples)
        guard channels > 0, frames > 0, frame.sample_rate > 0, let data = frame.p_data else { return nil }
        guard frame.FourCC == NDIlib_FourCC_audio_type_FLTP else {
            if !droppedFormatLogged {
                droppedFormatLogged = true
                sharedKitLog("'\(source.name)': dropping audio in unsupported format \(String(format: "0x%08X", frame.FourCC))")
            }
            return nil
        }
        let stride = Int(frame.channel_stride_in_bytes)
        guard stride >= frames * MemoryLayout<Float>.size else { return nil }

        var samples = [Float](repeating: 0, count: channels * frames)
        samples.withUnsafeMutableBufferPointer { out in
            guard let outBase = out.baseAddress else { return }
            for channel in 0..<channels {
                let src = data.advanced(by: channel * stride).assumingMemoryBound(to: Float.self)
                outBase.advanced(by: channel * frames).update(from: src, count: frames)
            }
        }
        return NDIAudioBuffer(sampleRate: Double(frame.sample_rate), channels: channels, frameCount: frames, samples: samples)
    }

    private func publishConnection(_ connected: Bool) {
        guard let onConnectionChange else { return }
        let sequence = stateLock.withLock { () -> Int in
            connectionSequence += 1
            return connectionSequence
        }
        Task { @MainActor [weak self] in
            guard let self,
                  self.stateLock.withLock({ self.isRunning && self.connectionSequence == sequence }) else { return }
            onConnectionChange(connected)
        }
    }
}
