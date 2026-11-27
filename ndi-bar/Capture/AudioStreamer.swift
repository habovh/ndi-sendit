// AudioStreamer.swift
// Owns one AVCaptureSession + one audio-only NDISender for the selected
// audio source (any Core Audio input: microphone, interface, virtual device).
//
// Pipeline:
//   AVCaptureSession ─► AVCaptureAudioDataOutput (planar Float32) ─► NDISender.sendAudio
//
// Delivery fires on a dedicated serial queue so we never touch the main actor
// on the hot path. Lifecycle mutation is main-actor isolated; the blocking
// AVCaptureSession start/stop calls run on a dedicated session queue.

import Foundation
// AVCaptureSession predates Sendable. Every cross-queue use here is
// confined to sessionQueue, so the preconcurrency import is sound.
@preconcurrency import AVFoundation
import CoreMedia

struct AudioSource: Identifiable, Equatable {
    static let systemDefaultID = "__ndi_bar_system_default_microphone__"

    let id: String
    let name: String
}

/// Capture settings for the audio source.
struct AudioStreamSettings: Equatable, Sendable {
    /// `AVCaptureDevice.uniqueID` of the audio input to capture.
    var deviceID: String
}

enum AudioStreamerError: Error, LocalizedError {
    case senderCreationFailed
    case sourceUnavailable
    case configurationFailed(String)

    var errorDescription: String? {
        switch self {
        case .senderCreationFailed:
            return "NDI sender creation failed."
        case .sourceUnavailable:
            return "The selected audio source is not available."
        case .configurationFailed(let reason):
            return "Audio capture setup failed: \(reason)"
        }
    }
}

// Lifecycle mutation is main-actor isolated. Callback-facing state is either
// immutable or published before delivery starts, and teardown drains the
// delivery queue before releasing resources.
final class AudioStreamer: NSObject, @unchecked Sendable {

    let settings: AudioStreamSettings
    let ndiSourceName: String

    private let sessionQueue = DispatchQueue(
        label: "com.ryanvogel.ndi-bar.audio-session",
        qos: .userInitiated
    )
    private let audioQueue = DispatchQueue(
        label: "com.ryanvogel.ndi-bar.audio",
        qos: .userInitiated
    )

    // Main-actor lifecycle-confined. Publication happens before the session
    // starts delivering; clearing happens only after capture stops and the
    // callback queue drains. Callbacks therefore read this without hot-path
    // locking.
    private var sender: NDISender?
    private var session: AVCaptureSession?
    private var runtimeErrorObserver: NSObjectProtocol?
    private var connectionTimer: DispatchSourceTimer?
    private let connectionCountLock = NSLock()
    private var cachedConnectionCount: Int32 = 0
    private let lifecycleLock = NSLock()
    private var isStopping = false

    // Written on audioQueue; read at stop after the queue drains.
    private var audioSubmissions: UInt64 = 0
    private var droppedBuffers: UInt64 = 0

    /// Exposed so the UI can show "2 listeners" etc.
    var connectionCount: Int32 {
        connectionCountLock.withLock { cachedConnectionCount }
    }

    /// Called on the polling queue whenever the number of connected NDI
    /// receivers changes. Set before `start()`; never mutated afterwards.
    var onConnectionCountChange: (@Sendable (Int32) -> Void)?

    init(settings: AudioStreamSettings, ndiSourceName: String) {
        self.settings = settings
        self.ndiSourceName = ndiSourceName
    }

    // MARK: Lifecycle

    @MainActor
    func start() async throws {
        guard session == nil else { return }

        lifecycleLock.withLock { isStopping = false }

        guard let newSender = await NDISender.create(name: ndiSourceName) else {
            throw AudioStreamerError.senderCreationFailed
        }
        // No capture callback can run yet. Starting the session below
        // publishes the fully initialized sender to the delivery queue.
        sender = newSender

        do {
            let builtSession = try await buildSession()
            session = builtSession
            observeRuntimeErrors(of: builtSession)
            await startRunning(builtSession)
            startConnectionPolling()
            NSLog("[ndi-bar] started '\(ndiSourceName)' device=\(settings.deviceID)")
        } catch {
            await teardownSession()
            await destroyPublishedSender()
            throw error
        }
    }

    @MainActor
    func stop() async {
        lifecycleLock.withLock { isStopping = true }
        connectionTimer?.cancel()
        connectionTimer = nil
        await teardownSession()
        setCachedConnectionCount(0)
        await destroyPublishedSender()
        NSLog("[ndi-bar] stopped '\(ndiSourceName)' audio=\(audioSubmissions) dropped=\(droppedBuffers)")
    }

    // MARK: Session construction

    private func buildSession() async throws -> AVCaptureSession {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [self] in
                do {
                    continuation.resume(returning: try makeConfiguredSession())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs on sessionQueue.
    private func makeConfiguredSession() throws -> AVCaptureSession {
        guard let device = AVCaptureDevice(uniqueID: settings.deviceID) else {
            throw AudioStreamerError.sourceUnavailable
        }

        let session = AVCaptureSession()
        session.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw AudioStreamerError.configurationFailed("audio input: \(error.localizedDescription)")
        }
        guard session.canAddInput(input) else {
            throw AudioStreamerError.configurationFailed("audio input was rejected by the session")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        // Ask AVFoundation to convert to NDI's native planar Float32 so
        // interfaces delivering 24-bit integer PCM are not silently dropped.
        // Sample rate and channel count stay at the device's native values.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false
        ]
        output.setSampleBufferDelegate(self, queue: audioQueue)
        guard session.canAddOutput(output) else {
            throw AudioStreamerError.configurationFailed("audio output was rejected by the session")
        }
        session.addOutput(output)

        session.commitConfiguration()
        return session
    }

    private func startRunning(_ session: AVCaptureSession) async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                session.startRunning()
                continuation.resume()
            }
        }
    }

    @MainActor
    private func teardownSession() async {
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            runtimeErrorObserver = nil
        }
        if let session {
            await withCheckedContinuation { continuation in
                sessionQueue.async {
                    if session.isRunning { session.stopRunning() }
                    continuation.resume()
                }
            }
        }
        // stopRunning prevents new samples; this barrier waits for already
        // enqueued callbacks before the sender they reference is destroyed.
        await drain(audioQueue)
        session = nil
    }

    private func observeRuntimeErrors(of session: AVCaptureSession) {
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let stopping = self.lifecycleLock.withLock { self.isStopping }
            guard !stopping else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            NSLog("[ndi-bar] audio session runtime error: \(error?.localizedDescription ?? "unknown")")
            var userInfo: [AnyHashable: Any] = [:]
            if let error { userInfo["error"] = error }
            NotificationCenter.default.post(
                name: .audioStreamFailed,
                object: self,
                userInfo: userInfo
            )
        }
    }

    // MARK: Connection polling

    private func startConnectionPolling() {
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, let sender = self.sender else { return }
            let count = sender.connectionCount
            let changed = self.connectionCountLock.withLock {
                defer { self.cachedConnectionCount = count }
                return self.cachedConnectionCount != count
            }
            if changed { self.onConnectionCountChange?(count) }
        }
        connectionTimer = timer
        timer.resume()
    }

    private func setCachedConnectionCount(_ count: Int32) {
        connectionCountLock.withLock { cachedConnectionCount = count }
    }

    // MARK: Teardown helpers

    @MainActor
    private func destroyPublishedSender() async {
        guard let sender else { return }
        // The callback queue has already drained, so clearing cannot race a
        // read and this strong local keeps the sender alive until destruction.
        self.sender = nil
        await sender.destroy()
    }

    @MainActor
    private func drain(_ queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}

// MARK: - Sample delivery

extension AudioStreamer: AVCaptureAudioDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard sampleBuffer.isValid, let sender = self.sender else { return }
        if sender.sendAudio(sampleBuffer: sampleBuffer) {
            audioSubmissions += 1
        } else {
            droppedBuffers += 1
            if droppedBuffers == 1 {
                NSLog("[ndi-bar] '\(ndiSourceName)': dropped an audio buffer in an unsupported PCM format")
            }
        }
    }
}

extension Notification.Name {
    static let audioStreamFailed = Notification.Name("com.ryanvogel.ndi-bar.audioStreamFailed")
}
