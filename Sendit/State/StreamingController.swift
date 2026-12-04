// StreamingController.swift
// Central coordinator: owns the audio source list and the single AudioStreamer
// that broadcasts the selected input as an audio-only NDI source.
// Publishes state for SwiftUI / menubar observation.

import Foundation
import AppKit
import AVFoundation
import Combine
import SharedKit

@MainActor
final class StreamingController: ObservableObject {

    // MARK: Persisted preferences

    private enum Keys {
        static let sourceName = "sourceName"
        static let selectedAudioSourceID = "selectedAudioSourceID"
        static let capturesOnDemand = "capturesOnDemand"
        static let startsSharingOnLaunch = "startsSharingOnLaunch"
    }

    /// Source name used when the user leaves the field empty.
    static let defaultSourceName = "Sendit"

    /// What the user typed; empty means `defaultSourceName`.
    @Published var sourceName: String {
        didSet {
            UserDefaults.standard.set(sourceName, forKey: Keys.sourceName)
            scheduleActiveStreamRestart()
        }
    }
    @Published var selectedAudioSourceID: String {
        didSet {
            if selectedAudioSourceID == AudioSource.systemDefaultID {
                UserDefaults.standard.removeObject(forKey: Keys.selectedAudioSourceID)
            } else {
                UserDefaults.standard.set(selectedAudioSourceID, forKey: Keys.selectedAudioSourceID)
            }
            scheduleActiveStreamRestart()
        }
    }
    /// Keep the NDI source announced but open the input only while at least
    /// one receiver is connected.
    @Published var capturesOnDemand: Bool {
        didSet {
            UserDefaults.standard.set(capturesOnDemand, forKey: Keys.capturesOnDemand)
            scheduleActiveStreamRestart()
        }
    }
    /// Start sharing as soon as the app finishes launching.
    @Published var startsSharingOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(startsSharingOnLaunch, forKey: Keys.startsSharingOnLaunch)
        }
    }

    // MARK: Observable state

    @Published private(set) var audioSources: [AudioSource] = []
    @Published private(set) var isStreaming: Bool = false {
        didSet {
            guard isStreaming != oldValue else { return }
            listenerCount = isStreaming ? max(0, Int(streamer?.connectionCount ?? 0)) : nil
            if !isStreaming { capturingDeviceID = nil }
        }
    }
    /// uniqueID of the input currently open, or `nil` while the device is
    /// closed (not sharing, or sharing on demand with nobody listening).
    @Published private(set) var capturingDeviceID: String?
    /// Number of NDI receivers connected to the source, updated live.
    /// `nil` while the source isn't being shared.
    @Published private(set) var listenerCount: Int?
    @Published private(set) var ndiReady: Bool = false
    /// True once loading libndi was attempted and failed (unlike `!ndiReady`,
    /// which is also true before the first attempt at launch).
    @Published private(set) var ndiRuntimeMissing: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var microphoneAuthorization: AVAuthorizationStatus =
        AVCaptureDevice.authorizationStatus(for: .audio)

    var microphonePermissionGranted: Bool {
        microphoneAuthorization == .authorized
    }

    /// True once the user (or MDM) has refused microphone access. Only
    /// System Settings can undo this; re-requesting is a silent no-op.
    var microphonePermissionDenied: Bool {
        microphoneAuthorization == .denied || microphoneAuthorization == .restricted
    }

    var selectedAudioSourceUnavailable: Bool {
        selectedAudioSourceID != AudioSource.systemDefaultID &&
            !audioSources.contains { $0.id == selectedAudioSourceID }
    }

    var isCapturing: Bool { capturingDeviceID != nil }

    /// Display name of the input currently open.
    var capturingDeviceName: String? {
        guard let capturingDeviceID else { return nil }
        return audioSources.first(where: { $0.id == capturingDeviceID })?.name
            ?? AVCaptureDevice(uniqueID: capturingDeviceID)?.localizedName
    }

    /// Name the source is (or will be) announced under on the network.
    var ndiSourceName: String {
        let trimmed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultSourceName : trimmed
    }

    /// What receivers list: NDI always prefixes the source name with this
    /// Mac's uppercased hostname, e.g. "MY-MAC.LOCAL (Sendit)".
    var ndiFullSourceName: String {
        "\(Self.ndiMachineName) (\(ndiSourceName))"
    }

    /// NDI's machine name: `gethostname()` uppercased, matching what the
    /// runtime announces (checked against NDI 5.6).
    static let ndiMachineName: String = {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count) == 0 else { return "THIS-MAC" }
        let name = String(cString: buffer)
        return name.isEmpty ? "THIS-MAC" : name.uppercased()
    }()

    // MARK: Internals

    private var streamer: AudioStreamer?
    private var desiredActive = false
    private var pendingRestart = false
    private var lifecycleTask: Task<Void, Never>?
    private var restartDebounceTask: Task<Void, Never>?
    private var stopAllDepth = 0
    private var isShuttingDown = false

    private var acceptsNewStreams: Bool {
        stopAllDepth == 0 && !isShuttingDown
    }

    init() {
        let d = UserDefaults.standard
        self.sourceName = d.string(forKey: Keys.sourceName) ?? ""
        self.selectedAudioSourceID = d.string(forKey: Keys.selectedAudioSourceID) ?? AudioSource.systemDefaultID
        self.capturesOnDemand = d.object(forKey: Keys.capturesOnDemand) as? Bool ?? true
        self.startsSharingOnLaunch = d.bool(forKey: Keys.startsSharingOnLaunch)

        NotificationCenter.default.addObserver(
            forName: .audioStreamFailed,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let failedStreamer = note.object as? AudioStreamer
            let errorDescription = (note.userInfo?["error"] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self,
                      let failedStreamer,
                      self.streamer === failedStreamer else { return }
                self.desiredActive = false
                self.isStreaming = false
                if let errorDescription { self.lastError = errorDescription }
                self.ensureLifecycleTask()
            }
        }

        // Keep the device list current as interfaces are plugged in or out.
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshAudioSources()
                }
            }
        }
    }

    // MARK: Bootstrap

    func boot() async {
        loadNDIRuntime()
        refreshPermissionState()
        refreshAudioSources()

        if startsSharingOnLaunch, ndiReady, !microphonePermissionDenied {
            await start()
        }
    }

    /// Loads libndi if it isn't loaded yet. Safe to call again after the
    /// user installs the runtime (onboarding's "Check Again").
    func loadNDIRuntime() {
        guard !ndiReady else { return }
        #if DEBUG
        // Debug builds only: pretend libndi is missing to exercise the
        // onboarding / menu flows on a machine that has the runtime, e.g.
        //   make run RUN_ARGS="-SenditSimulateMissingNDI YES -hasCompletedOnboarding NO"
        if UserDefaults.standard.bool(forKey: "SenditSimulateMissingNDI") {
            ndiReady = false
            ndiRuntimeMissing = true
            lastError = NDILibrary.LoadError.libraryMissing.localizedDescription
            NSLog("[sendit] SenditSimulateMissingNDI is set; not loading NDI")
            return
        }
        #endif
        do {
            try NDILibrary.shared.load()
            ndiReady = true
            ndiRuntimeMissing = false
            lastError = nil
        } catch {
            ndiReady = false
            ndiRuntimeMissing = true
            lastError = error.localizedDescription
            NSLog("[sendit] NDI load failed: \(error.localizedDescription)")
        }
    }

    /// Shows macOS's microphone prompt if access was never decided.
    func requestMicrophoneAccess() async {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else {
            refreshPermissionState()
            return
        }
        _ = await AVCaptureDevice.requestAudioAccess()
        refreshPermissionState()
        refreshAudioSources()
    }

    /// Re-query TCC. Call when the menu opens or the app becomes active,
    /// since grant state normally doesn't change mid-session.
    func refreshPermissionState() {
        microphoneAuthorization = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func refreshAudioSources() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        audioSources = session.devices.map {
            AudioSource(id: $0.uniqueID, name: $0.localizedName)
        }
    }

    func selectAudioSource(_ id: String) {
        selectedAudioSourceID = id
        refreshAudioSources()
    }

    // MARK: Start / stop

    func toggleStreaming() {
        if desiredActive {
            desiredActive = false
        } else {
            guard acceptsNewStreams else { return }
            desiredActive = true
        }
        ensureLifecycleTask()
    }

    func start() async {
        guard acceptsNewStreams else { return }
        desiredActive = true
        ensureLifecycleTask()
        await lifecycleTask?.value
    }

    func stop() async {
        desiredActive = false
        ensureLifecycleTask()
        await lifecycleTask?.value
    }

    func stopAll() async {
        stopAllDepth += 1
        defer { stopAllDepth -= 1 }

        restartDebounceTask?.cancel()
        restartDebounceTask = nil
        desiredActive = false
        pendingRestart = false

        if streamer != nil {
            ensureLifecycleTask()
        }
        while let task = lifecycleTask {
            await task.value
        }
        // No lifecycle task is transitional now, so streamer ownership is
        // the authoritative final running-state snapshot.
        isStreaming = streamer != nil
    }

    /// Final shutdown barrier. Once this returns capture has stopped and the
    /// NDI sender has been destroyed, so unloading libndi is safe.
    func shutdown() async {
        isShuttingDown = true
        await stopAll()
    }

    private func ensureLifecycleTask() {
        guard lifecycleTask == nil else { return }
        lifecycleTask = Task { @MainActor [weak self] in
            await self?.reconcileLifecycle()
            self?.lifecycleTask = nil
        }
    }

    private func reconcileLifecycle() async {
        while true {
            if !desiredActive {
                pendingRestart = false
                guard let streamer else { return }
                isStreaming = false
                await streamer.stop()
                if self.streamer === streamer { self.streamer = nil }
                continue
            }

            if let streamer {
                guard pendingRestart else { return }
                pendingRestart = false
                isStreaming = false
                await streamer.stop()
                if self.streamer === streamer { self.streamer = nil }
                continue
            }

            // No active instance means the next start already receives the
            // latest settings; no second restart is needed.
            pendingRestart = false
            guard ndiReady else {
                desiredActive = false
                lastError = "NDI runtime not loaded — reinstall Sendit, or install the NDI SDK from https://ndi.video/sdk."
                return
            }
            guard await ensureAudioSourceReady() else {
                desiredActive = false
                return
            }
            // Main-actor awaits are reentrant. Stop All or a user toggle may
            // have withdrawn this request while permission UI was pending.
            guard acceptsNewStreams, desiredActive else { return }

            let newStreamer = AudioStreamer(settings: currentStreamSettings, ndiSourceName: ndiSourceName)
            newStreamer.onConnectionCountChange = { [weak self, weak newStreamer] count in
                guard let self, let newStreamer,
                      self.streamer === newStreamer, self.isStreaming else { return }
                self.listenerCount = count
            }
            newStreamer.onCaptureDeviceChange = { [weak self, weak newStreamer] deviceID in
                guard let self, let newStreamer, self.streamer === newStreamer else { return }
                self.capturingDeviceID = deviceID
            }
            streamer = newStreamer
            do {
                try await newStreamer.start()
                guard streamer === newStreamer else { continue }
                if acceptsNewStreams, desiredActive {
                    isStreaming = true
                    lastError = nil
                }
            } catch {
                NSLog("[sendit] audio source start failed: \(error)")
                if streamer === newStreamer { streamer = nil }
                desiredActive = false
                isStreaming = false
                lastError = error.localizedDescription
                return
            }
        }
    }

    private var currentStreamSettings: AudioStreamSettings {
        AudioStreamSettings(
            deviceID: selectedAudioSourceID == AudioSource.systemDefaultID ? nil : selectedAudioSourceID,
            capturesOnDemand: capturesOnDemand
        )
    }

    private func scheduleActiveStreamRestart() {
        guard desiredActive else { return }
        restartDebounceTask?.cancel()
        restartDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self else { return }
            if self.desiredActive, let streamer = self.streamer {
                if streamer.ndiSourceName != self.ndiSourceName {
                    // A new name needs a new NDI sender; receivers must
                    // reselect the source.
                    self.pendingRestart = true
                    self.ensureLifecycleTask()
                } else {
                    // Input / capture-mode changes swap the capture session
                    // behind the existing sender; receivers stay connected.
                    streamer.apply(self.currentStreamSettings)
                }
            }
            self.restartDebounceTask = nil
        }
    }

    // MARK: Permissions

    /// Deep-links to System Settings → Privacy & Security → Microphone.
    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func ensureAudioSourceReady() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphoneAuthorization = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAudioAccess()
            refreshPermissionState()
            guard granted else {
                lastError = "Microphone permission was not granted."
                return false
            }
        case .denied, .restricted:
            refreshPermissionState()
            lastError = "Microphone permission is denied. Enable it in System Settings → Privacy & Security → Microphone."
            return false
        @unknown default:
            refreshPermissionState()
            lastError = "Microphone permission state is unknown."
            return false
        }

        refreshAudioSources()
        if selectedAudioSourceID == AudioSource.systemDefaultID {
            guard AVCaptureDevice.default(for: .audio) != nil else {
                lastError = "No audio input detected. Connect an audio input and try again."
                return false
            }
            return true
        }
        guard audioSources.contains(where: { $0.id == selectedAudioSourceID }) else {
            lastError = "Selected audio source is not available. Choose another source or use System Default."
            return false
        }
        return true
    }
}

// MARK: - Helpers

private extension AVCaptureDevice {
    static func requestAudioAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
