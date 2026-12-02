// AudioStreamer.swift
// Owns one audio-only NDISender and, while needed, one AVCaptureSession for
// the selected audio source (any Core Audio input: microphone, interface,
// virtual device).
//
// Pipeline:
//   AVCaptureSession ─► AVCaptureAudioDataOutput (planar Float32) ─► NDISender.sendAudio
//
// On-demand capture: the NDI source is announced as soon as `start()`
// returns, but the input device is only opened while at least one NDI
// receiver is connected, and closed again `idleCaptureGracePeriod` after the
// last one leaves. macOS's microphone-in-use indicator therefore only shows
// while someone is actually listening.
//
// Seamless switching: `apply(_:)` changes the input or capture mode in place.
// The NDI sender (and so every receiver connection) stays up; only the
// AVCaptureSession behind it is swapped, leaving a short audio gap.
//
// Metadata: on start, on every input switch and when capture opens, the
// sender publishes the standard `<ndi_product>` element plus a Sendit-
// specific `<sendit_audio_source>` element naming the input. Both are set as
// connection metadata (for receivers that connect later) and sent as a
// metadata frame to receivers already connected.
//
// Delivery fires on a dedicated serial queue so we never touch the main actor
// on the hot path. Lifecycle mutation is main-actor isolated; the blocking
// AVCaptureSession start/stop calls run on a dedicated session queue.

import Foundation
// AVCaptureSession predates Sendable. Every cross-queue use here is
// confined to sessionQueue, so the preconcurrency import is sound.
@preconcurrency import AVFoundation
import CoreMedia
import SharedKit

struct AudioSource: Identifiable, Equatable {
    static let systemDefaultID = "__sendit_system_default_audio_source__"

    let id: String
    let name: String
}

/// Capture settings for the audio source.
struct AudioStreamSettings: Equatable, Sendable {
    /// `AVCaptureDevice.uniqueID` of the audio input to capture, or `nil` for
    /// the system default input (resolved each time capture starts).
    var deviceID: String?
    /// Open the input only while at least one NDI receiver is connected.
    var capturesOnDemand: Bool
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
    /// How long the input stays open after the last receiver disconnects.
    /// Absorbs receivers that briefly drop and reconnect.
    static let idleCaptureGracePeriod: Duration = .seconds(3)

    /// Main actor. Changed in place by `apply(_:)`.
    private(set) var settings: AudioStreamSettings
    let ndiSourceName: String

    /// Main actor. Called whenever the number of connected receivers changes.
    /// Set before `start()`.
    var onConnectionCountChange: (@MainActor (Int) -> Void)?
    /// Main actor. Called with the opened device's uniqueID when capture
    /// starts, and `nil` when it stops. Set before `start()`.
    var onCaptureDeviceChange: (@MainActor (String?) -> Void)?

    private let sessionQueue = DispatchQueue(
        label: "io.becker.ndi-sendit.audio-session",
        qos: .userInitiated
    )
    private let audioQueue = DispatchQueue(
        label: "io.becker.ndi-sendit.audio",
        qos: .userInitiated
    )

    // Main-actor lifecycle-confined. Publication happens before any session
    // starts delivering; clearing happens only after capture stops and the
    // callback queue drains. Callbacks therefore read this without hot-path
    // locking.
    private var sender: NDISender?
    private var connectionTimer: DispatchSourceTimer?
    private let connectionCountLock = NSLock()
    private var cachedConnectionCount: Int32 = 0

    // Main-actor capture state.
    private var session: AVCaptureSession?
    /// `settings.deviceID` the open session was built for (nil = default).
    private var sessionRequestedDeviceID: String?
    /// Name of the device the open session captures.
    private var sessionDeviceName: String?
    private var runtimeErrorObserver: NSObjectProtocol?
    private var desiredCapture = false
    private var captureTask: Task<Void, Never>?
    private var idleStopTask: Task<Void, Never>?
    private var isStopping = false

    // Written on audioQueue; read at stop after the queue drains.
    private var audioSubmissions: UInt64 = 0
    private var droppedBuffers: UInt64 = 0

    /// Exposed so the UI can show "2 listeners" etc.
    var connectionCount: Int32 {
        connectionCountLock.withLock { cachedConnectionCount }
    }

    init(settings: AudioStreamSettings, ndiSourceName: String) {
        self.settings = settings
        self.ndiSourceName = ndiSourceName
    }

    // MARK: Lifecycle

    /// Announces the NDI source. In always-on mode this also opens the input
    /// and throws if that fails; in on-demand mode the input opens later.
    @MainActor
    func start() async throws {
        guard sender == nil else { return }
        isStopping = false

        guard let newSender = await NDISender.create(name: ndiSourceName) else {
            throw AudioStreamerError.senderCreationFailed
        }
        // No capture callback can run yet. Starting a session later
        // publishes the fully initialized sender to the delivery queue.
        sender = newSender

        publishMetadata()

        if !settings.capturesOnDemand {
            do {
                desiredCapture = true
                try await startCapture()
            } catch {
                desiredCapture = false
                await stopCapture()
                await destroyPublishedSender()
                throw error
            }
        }
        startConnectionPolling()
        NSLog("[sendit] announced '\(ndiSourceName)' device=\(settings.deviceID ?? "system default") onDemand=\(settings.capturesOnDemand)")
    }

    @MainActor
    func stop() async {
        isStopping = true
        connectionTimer?.cancel()
        connectionTimer = nil
        idleStopTask?.cancel()
        idleStopTask = nil
        desiredCapture = false

        // Let an in-flight capture start/stop settle; the reconcile loop sees
        // the stop request and closes any session it just opened.
        while let task = captureTask {
            await task.value
        }
        await stopCapture()
        // The polling timer also runs on audioQueue.
        await drain(audioQueue)
        setCachedConnectionCount(0)
        await destroyPublishedSender()
        NSLog("[sendit] stopped '\(ndiSourceName)' audio=\(audioSubmissions) dropped=\(droppedBuffers)")
    }

    // MARK: In-place settings changes

    /// Switches the input and/or capture mode without recreating the NDI
    /// sender, so connected receivers stay connected.
    @MainActor
    func apply(_ newSettings: AudioStreamSettings) {
        guard newSettings != settings else { return }
        let deviceChanged = newSettings.deviceID != settings.deviceID
        settings = newSettings
        guard sender != nil, !isStopping else { return }
        NSLog("[sendit] '\(ndiSourceName)' switching in place device=\(newSettings.deviceID ?? "system default") onDemand=\(newSettings.capturesOnDemand)")
        if deviceChanged { publishMetadata() }

        idleStopTask?.cancel()
        idleStopTask = nil
        if newSettings.capturesOnDemand {
            setDesiredCapture(connectionCount > 0)
        } else {
            setDesiredCapture(true)
        }
    }

    // MARK: On-demand capture

    @MainActor
    private func handleConnectionCount(_ count: Int) {
        guard !isStopping else { return }
        onConnectionCountChange?(count)
        guard settings.capturesOnDemand else { return }

        if count > 0 {
            idleStopTask?.cancel()
            idleStopTask = nil
            setDesiredCapture(true)
        } else if desiredCapture, idleStopTask == nil {
            idleStopTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: Self.idleCaptureGracePeriod)
                } catch {
                    return
                }
                guard let self else { return }
                self.idleStopTask = nil
                self.setDesiredCapture(false)
            }
        }
    }

    /// Always (re)runs the reconcile loop, which also performs device
    /// switches when the open session no longer matches `settings`.
    @MainActor
    private func setDesiredCapture(_ desired: Bool) {
        desiredCapture = desired
        guard captureTask == nil else { return }
        captureTask = Task { @MainActor [weak self] in
            await self?.reconcileCapture()
            self?.captureTask = nil
        }
    }

    @MainActor
    private func reconcileCapture() async {
        while true {
            let wantsCapture = desiredCapture && !isStopping
            if wantsCapture, session == nil {
                do {
                    try await startCapture()
                } catch {
                    NSLog("[sendit] on-demand capture failed: \(error)")
                    desiredCapture = false
                    await stopCapture()
                    reportFailure(error)
                    return
                }
                continue
            }
            if !wantsCapture, session != nil {
                await stopCapture()
                continue
            }
            if wantsCapture, session != nil, sessionRequestedDeviceID != settings.deviceID {
                // Input switch: close the old device; the next pass opens
                // the new one. The sender stays up throughout.
                await stopCapture()
                continue
            }
            return
        }
    }

    @MainActor
    private func startCapture() async throws {
        let requestedDeviceID = settings.deviceID
        let (builtSession, deviceID, deviceName) = try await buildSession(requestedDeviceID: requestedDeviceID)
        session = builtSession
        sessionRequestedDeviceID = requestedDeviceID
        sessionDeviceName = deviceName
        observeRuntimeErrors(of: builtSession)
        await startRunning(builtSession)
        NSLog("[sendit] '\(ndiSourceName)' capturing device=\(deviceID)")
        onCaptureDeviceChange?(deviceID)
        // System Default may resolve to a different device than announced.
        publishMetadata()
    }

    @MainActor
    private func stopCapture() async {
        guard session != nil else { return }
        await teardownSession()
        sessionRequestedDeviceID = nil
        sessionDeviceName = nil
        NSLog("[sendit] '\(ndiSourceName)' input closed")
        onCaptureDeviceChange?(nil)
    }

    @MainActor
    private func reportFailure(_ error: Error) {
        guard !isStopping else { return }
        NotificationCenter.default.post(
            name: .audioStreamFailed,
            object: self,
            userInfo: ["error": error]
        )
    }

    // MARK: Session construction

    private func buildSession(requestedDeviceID: String?) async throws -> (AVCaptureSession, String, String) {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [self] in
                do {
                    continuation.resume(returning: try makeConfiguredSession(requestedDeviceID: requestedDeviceID))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs on sessionQueue. Resolves the device at capture time so System
    /// Default follows whatever the default input currently is.
    private func makeConfiguredSession(requestedDeviceID: String?) throws -> (AVCaptureSession, String, String) {
        let resolved: AVCaptureDevice?
        if let deviceID = requestedDeviceID {
            resolved = AVCaptureDevice(uniqueID: deviceID)
        } else {
            resolved = AVCaptureDevice.default(for: .audio)
        }
        guard let device = resolved else {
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
        return (session, device.uniqueID, device.localizedName)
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
        // enqueued callbacks before the session is released.
        await drain(audioQueue)
        session = nil
    }

    @MainActor
    private func observeRuntimeErrors(of session: AVCaptureSession) {
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self else { return }
                NSLog("[sendit] audio session runtime error: \(error?.localizedDescription ?? "unknown")")
                self.reportFailure(error ?? AudioStreamerError.configurationFailed("the capture session stopped unexpectedly"))
            }
        }
    }

    // MARK: Metadata

    /// Publishes product + input-name metadata on the audio queue, so it is
    /// serialized with audio sends and always runs before the sender is
    /// destroyed (stop drains that queue first).
    @MainActor
    private func publishMetadata() {
        guard let sender else { return }
        let elements = [
            Self.productMetadata,
            Self.audioSourceMetadata(name: announcedDeviceName),
        ]
        audioQueue.async {
            sender.publishMetadata(elements)
        }
    }

    /// The open device if capturing, else the device the settings point at.
    @MainActor
    private var announcedDeviceName: String {
        if let sessionDeviceName { return sessionDeviceName }
        if let deviceID = settings.deviceID {
            return AVCaptureDevice(uniqueID: deviceID)?.localizedName ?? "Unavailable input"
        }
        return AVCaptureDevice.default(for: .audio)?.localizedName ?? "System Default"
    }

    /// Standard NDI product identification, as in the SDK's send examples.
    private static let productMetadata: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "<ndi_product long_name=\"Sendit audio sender\" short_name=\"Sendit\" manufacturer=\"Jordan Becker\" version=\"\(xmlEscaped(version))\" session=\"default\" model_name=\"Sendit\" serial=\"\"/>"
    }()

    /// NDI defines no standard element for "which input is this"; this is a
    /// namespaced, Sendit-specific element that receivers may ignore.
    private static func audioSourceMetadata(name: String) -> String {
        "<sendit_audio_source name=\"\(xmlEscaped(name))\"/>"
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    // MARK: Connection polling

    private func startConnectionPolling() {
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        // Cheap non-blocking call; a short interval keeps on-demand open latency low.
        timer.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, let sender = self.sender else { return }
            let count = sender.connectionCount
            let changed = self.connectionCountLock.withLock {
                defer { self.cachedConnectionCount = count }
                return self.cachedConnectionCount != count
            }
            guard changed else { return }
            // DispatchQueue.main keeps FIFO order across polls.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleConnectionCount(Int(max(0, count)))
                }
            }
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
        // Capture is stopped and the callback queue has drained, so clearing
        // cannot race a read and this strong local keeps the sender alive
        // until destruction.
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
                NSLog("[sendit] '\(ndiSourceName)': dropped an audio buffer in an unsupported PCM format")
            }
        }
    }
}

extension Notification.Name {
    static let audioStreamFailed = Notification.Name("io.becker.ndi-sendit.audioStreamFailed")
}
