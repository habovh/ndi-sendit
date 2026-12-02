// MonitorController.swift
// Central coordinator for Monitorit: loads the NDI runtime, discovers NDI
// sources, and plays the selected one through the output engine. Publishes
// state for SwiftUI / menubar observation.
//
// Playback is built for several sources at once (one SourcePlayer per
// source, mixed with per-source volume); the UI currently lets you pick one.

import Foundation
import AppKit
import Combine
import SharedKit

/// How much audio to buffer before playing: less delay vs. more resilience
/// to network hiccups.
enum BufferSize: String, CaseIterable, Identifiable {
    case low
    case normal
    case high

    var id: String { rawValue }

    /// Target latency in seconds.
    var latency: Double {
        switch self {
        case .low: return 0.030
        case .normal: return 0.060
        case .high: return 0.150
        }
    }

    var title: String {
        switch self {
        case .low: return "Low (30 ms)"
        case .normal: return "Normal (60 ms)"
        case .high: return "High (150 ms)"
        }
    }
}

@MainActor
final class MonitorController: ObservableObject {

    // MARK: Persisted preferences

    private enum Keys {
        static let selectedSourceName = "selectedSourceName"
        static let isListening = "isListening"
        static let isMuted = "isMuted"
        static let sourceVolumes = "sourceVolumes"
        static let outputDeviceUID = "outputDeviceUID"
        static let bufferSize = "bufferSize"
    }

    /// Full NDI name ("MACHINE (Source)") of the source to listen to.
    @Published var selectedSourceName: String? {
        didSet {
            UserDefaults.standard.set(selectedSourceName, forKey: Keys.selectedSourceName)
            reconcilePlayers()
        }
    }
    /// Whether to play the selected source. Persisted, so listening resumes
    /// at launch (and NDI reconnects by itself when the source comes back).
    @Published var isListening: Bool {
        didSet {
            UserDefaults.standard.set(isListening, forKey: Keys.isListening)
            reconcilePlayers()
        }
    }
    @Published var isMuted: Bool {
        didSet {
            UserDefaults.standard.set(isMuted, forKey: Keys.isMuted)
            output.isMuted = isMuted
        }
    }
    /// Output device UID; nil follows the system default output.
    @Published var outputDeviceUID: String? {
        didSet {
            UserDefaults.standard.set(outputDeviceUID, forKey: Keys.outputDeviceUID)
            output.setDevice(uid: outputDeviceUID)
        }
    }
    @Published var bufferSize: BufferSize {
        didSet {
            UserDefaults.standard.set(bufferSize.rawValue, forKey: Keys.bufferSize)
            for player in players.values {
                player.setTargetLatency(bufferSize.latency)
            }
        }
    }
    /// Per-source volume (0…1), keyed by full NDI name.
    @Published private(set) var sourceVolumes: [String: Float] {
        didSet { UserDefaults.standard.set(sourceVolumes, forKey: Keys.sourceVolumes) }
    }

    // MARK: Observable state

    /// Sources currently announced on the network, sorted by name.
    @Published private(set) var sources: [NDISource] = []
    /// True until discovery has reported its first list.
    @Published private(set) var isSearching = false
    @Published private(set) var ndiReady = false
    /// True once loading libndi was attempted and failed (unlike `!ndiReady`,
    /// which is also true before the first attempt at launch).
    @Published private(set) var ndiRuntimeMissing = false
    @Published private(set) var lastError: String?
    /// Connection state per playing source (full NDI name).
    @Published private(set) var connected: [String: Bool] = [:]
    @Published private(set) var outputDevices: [OutputDevice] = []

    var selectedSource: NDISource? {
        guard let selectedSourceName else { return nil }
        return sources.first { $0.name == selectedSourceName }
    }

    /// A source was chosen earlier but isn't on the network right now.
    var selectedSourceUnavailable: Bool {
        selectedSourceName != nil && selectedSource == nil && !isSearching
    }

    /// Sources grouped by machine, in display order.
    var sourcesByMachine: [(machine: String, sources: [NDISource])] {
        let groups = Dictionary(grouping: sources, by: \.machineName)
        return groups.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (machine: $0, sources: groups[$0] ?? []) }
    }

    /// Listening is on, a source is selected, and NDI can receive.
    var isPlaying: Bool {
        isListening && selectedSourceName != nil && ndiReady
    }

    var isSelectedSourceConnected: Bool {
        guard let selectedSourceName else { return false }
        return connected[selectedSourceName] ?? false
    }

    func volume(for sourceName: String) -> Float {
        sourceVolumes[sourceName] ?? 1
    }

    func setVolume(_ volume: Float, for sourceName: String) {
        let clamped = min(max(volume, 0), 1)
        sourceVolumes[sourceName] = clamped
        players[sourceName]?.setVolume(clamped)
    }

    /// Peak level (0…1, before volume) of a playing source since last read.
    func takePeak(for sourceName: String) -> Float {
        players[sourceName]?.takePeak() ?? 0
    }

    // MARK: Internals

    private let finder = NDISourceFinder()
    private var isDiscovering = false
    private let output: AudioOutputEngine
    private var players: [String: SourcePlayer] = [:]
    private var reconcileTask: Task<Void, Never>?
    private var isShuttingDown = false

    init() {
        let d = UserDefaults.standard
        let deviceUID = d.string(forKey: Keys.outputDeviceUID)
        self.output = AudioOutputEngine(deviceUID: deviceUID)
        self.selectedSourceName = d.string(forKey: Keys.selectedSourceName)
        self.isListening = d.bool(forKey: Keys.isListening)
        self.isMuted = d.bool(forKey: Keys.isMuted)
        self.outputDeviceUID = deviceUID
        self.sourceVolumes = (d.dictionary(forKey: Keys.sourceVolumes) as? [String: Float]) ?? [:]
        self.bufferSize = d.string(forKey: Keys.bufferSize).flatMap(BufferSize.init(rawValue:)) ?? .normal
        output.isMuted = isMuted
        output.onRebuild = { [weak self] in
            guard let self else { return }
            for player in self.players.values {
                player.reattach(to: self.output)
            }
        }
    }

    // MARK: Bootstrap

    func boot() {
        refreshOutputDevices()
        loadNDIRuntime()
    }

    func refreshOutputDevices() {
        outputDevices = OutputDevices.all()
    }

    /// Loads libndi if it isn't loaded yet, then starts discovery and any
    /// playback that should resume. Safe to call again after the user
    /// installs the runtime (onboarding's "Check Again").
    func loadNDIRuntime() {
        guard !ndiReady else { return }
        #if DEBUG
        // Debug builds only: pretend libndi is missing to exercise the
        // onboarding / menu flows on a machine that has the runtime, e.g.
        //   make run SCHEME=Monitorit RUN_ARGS="-MonitoritSimulateMissingNDI YES"
        if UserDefaults.standard.bool(forKey: "MonitoritSimulateMissingNDI") {
            ndiReady = false
            ndiRuntimeMissing = true
            lastError = NDILibrary.LoadError.libraryMissing.localizedDescription
            NSLog("[monitorit] MonitoritSimulateMissingNDI is set; not loading NDI")
            return
        }
        #endif
        do {
            try NDILibrary.shared.load()
            ndiRuntimeMissing = false
            lastError = nil
        } catch {
            ndiRuntimeMissing = true
            lastError = error.localizedDescription
            NSLog("[monitorit] NDI load failed: \(error.localizedDescription)")
            return
        }
        guard NDILibrary.shared.supportsReceiving else {
            lastError = "This NDI runtime can't receive sources. Install a current NDI Tools or NDI SDK."
            NSLog("[monitorit] NDI runtime lacks find/receive entry points")
            return
        }
        ndiReady = true
        startDiscovery()
        reconcilePlayers()
    }

    private func startDiscovery() {
        guard !isDiscovering else { return }
        isDiscovering = true
        isSearching = true
        finder.start { [weak self] sources in
            guard let self, self.isDiscovering else { return }
            if self.sources != sources {
                NSLog("[monitorit] NDI sources: \(sources.map(\.name))")
            }
            self.sources = sources
            self.isSearching = false
        }
    }

    // MARK: Selection

    /// Selects `source`, or clears the selection when it's already selected.
    func toggleSelection(_ source: NDISource) {
        selectedSourceName = selectedSourceName == source.name ? nil : source.name
    }

    // MARK: Playback

    /// Source names that should be playing right now.
    private var desiredSourceNames: Set<String> {
        guard isPlaying, !isShuttingDown, let selectedSourceName else { return [] }
        return [selectedSourceName]
    }

    /// Starts/stops players until they match `desiredSourceNames`. Runs as a
    /// single serialized task so overlapping changes can't race.
    private func reconcilePlayers() {
        guard reconcileTask == nil else { return }
        reconcileTask = Task { @MainActor [weak self] in
            while let self {
                let desired = self.desiredSourceNames
                let current = Set(self.players.keys)
                if desired == current { break }

                for name in current.subtracting(desired) {
                    guard let player = self.players.removeValue(forKey: name) else { continue }
                    self.connected[name] = nil
                    await player.stop()
                }
                for name in desired.subtracting(current) {
                    let source = self.sources.first { $0.name == name } ?? NDISource(name: name)
                    let player = SourcePlayer(source: source, targetLatency: self.bufferSize.latency)
                    player.onConnectionChange = { [weak self] isConnected in
                        self?.connected[name] = isConnected
                    }
                    self.players[name] = player
                    self.connected[name] = false
                    if await !player.start(output: self.output, volume: self.volume(for: name)) {
                        self.players[name] = nil
                        self.connected[name] = nil
                        self.lastError = "Couldn't start listening to \(name)."
                    }
                }
            }
            self?.reconcileTask = nil
        }
    }

    // MARK: Shutdown

    /// Final shutdown barrier: once this returns every receiver and the NDI
    /// finder are destroyed, so unloading libndi is safe.
    func shutdown() async {
        isShuttingDown = true
        isDiscovering = false
        reconcilePlayers()
        while let task = reconcileTask {
            await task.value
        }
        for player in players.values {
            await player.stop()
        }
        players.removeAll()
        output.stop()
        await finder.stop()
    }
}
