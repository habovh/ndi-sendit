// StreamingController.swift
// Central coordinator: owns the audio source list and the single AudioStreamer
// that broadcasts the selected input as an audio-only NDI source.
// Publishes state for SwiftUI / menubar observation.

import Foundation
import AppKit
import AVFoundation
import Combine

@MainActor
final class StreamingController: ObservableObject {

    // MARK: Persisted preferences

    private enum Keys {
        static let sourcePrefix = "sourcePrefix"
        static let selectedAudioSourceID = "selectedMicrophoneDeviceID"

        /// Pre-audio-only keys. Read once for migration, then removed.
        static let legacyCameraMicrophoneDeviceID = "cameraMicrophoneDeviceID"
        static let obsolete = [
            "fps", "resolutionCap", "limitTo1080p",
            "customResolutionWidth", "customResolutionHeight",
            "showsCursor", "captureAudio", "captureMicrophone",
            "selectedCameraDeviceID", "cameraMicrophoneDeviceID",
        ]
    }

    @Published var sourcePrefix: String {
        didSet {
            UserDefaults.standard.set(sourcePrefix, forKey: Keys.sourcePrefix)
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

    // MARK: Observable state

    @Published private(set) var audioSources: [AudioSource] = []
    @Published private(set) var isStreaming: Bool = false {
        didSet {
            guard isStreaming != oldValue else { return }
            listenerCount = isStreaming ? max(0, Int(streamer?.connectionCount ?? 0)) : nil
        }
    }
    /// Number of NDI receivers connected to the source, updated live.
    /// `nil` while the source isn't being shared.
    @Published private(set) var listenerCount: Int?
    @Published private(set) var ndiReady: Bool = false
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

    /// uniqueID of the input the running source actually captures
    /// (System Default is resolved to a concrete device at start).
    var activeAudioSourceID: String? {
        streamer?.settings.deviceID
    }

    /// Name the source is (or will be) announced under on the network.
    var ndiSourceName: String {
        "\(sourcePrefix) – Audio"
    }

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
        self.sourcePrefix = (d.string(forKey: Keys.sourcePrefix)?.nilIfEmpty) ?? Host.defaultSourcePrefix()

        // Migration: earlier builds kept a separate microphone choice for the
        // camera source. Adopt it when no audio source was ever chosen.
        let storedSource = d.string(forKey: Keys.selectedAudioSourceID)
            ?? d.string(forKey: Keys.legacyCameraMicrophoneDeviceID)
        self.selectedAudioSourceID = storedSource ?? AudioSource.systemDefaultID
        if let storedSource {
            d.set(storedSource, forKey: Keys.selectedAudioSourceID)
        }
        for key in Keys.obsolete {
            d.removeObject(forKey: key)
        }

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
        do {
            try NDILibrary.shared.load()
            ndiReady = true
            lastError = nil
        } catch {
            ndiReady = false
            lastError = error.localizedDescription
            NSLog("[ndi-bar] NDI load failed: \(error.localizedDescription)")
        }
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
                lastError = "NDI runtime not loaded — install the NDI SDK from https://ndi.video/sdk."
                return
            }
            guard await ensureAudioSourceReady() else {
                desiredActive = false
                return
            }
            // Main-actor awaits are reentrant. Stop All or a user toggle may
            // have withdrawn this request while permission UI was pending.
            guard acceptsNewStreams, desiredActive else { return }
            guard let settings = currentStreamSettings else {
                desiredActive = false
                lastError = "No audio source available. Connect an audio input and try again."
                return
            }

            let newStreamer = AudioStreamer(settings: settings, ndiSourceName: ndiSourceName)
            newStreamer.onConnectionCountChange = { [weak self, weak newStreamer] count in
                Task { @MainActor in
                    guard let self, let newStreamer,
                          self.streamer === newStreamer, self.isStreaming else { return }
                    self.listenerCount = Int(max(0, count))
                }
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
                NSLog("[ndi-bar] audio source start failed: \(error)")
                if streamer === newStreamer { streamer = nil }
                desiredActive = false
                isStreaming = false
                lastError = error.localizedDescription
                return
            }
        }
    }

    private var currentStreamSettings: AudioStreamSettings? {
        if selectedAudioSourceID == AudioSource.systemDefaultID {
            guard let device = AVCaptureDevice.default(for: .audio) else { return nil }
            return AudioStreamSettings(deviceID: device.uniqueID)
        }
        guard audioSources.contains(where: { $0.id == selectedAudioSourceID }) else {
            return nil
        }
        return AudioStreamSettings(deviceID: selectedAudioSourceID)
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
                if let settings = self.currentStreamSettings,
                   streamer.settings != settings
                    || streamer.ndiSourceName != self.ndiSourceName {
                    self.pendingRestart = true
                }
                self.ensureLifecycleTask()
            }
            self.restartDebounceTask = nil
        }
    }

    // MARK: Permissions

    func requestMicrophonePermission() async {
        _ = await AVCaptureDevice.requestAudioAccess()
        refreshPermissionState()
        refreshAudioSources()
    }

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

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private enum Host {
    static func defaultSourcePrefix() -> String {
        if let name = Host.computerName() { return name }
        return "Mac"
    }

    private static func computerName() -> String? {
        // Strip ".local" and any further domain components. Falls back to
        // nil on failure.
        if let name = ProcessInfo.processInfo.hostName
            .split(separator: ".")
            .first
            .map(String.init) {
            return name.isEmpty ? nil : name
        }
        return nil
    }
}

private extension AVCaptureDevice {
    static func requestAudioAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
