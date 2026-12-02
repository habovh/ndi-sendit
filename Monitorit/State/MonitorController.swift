// MonitorController.swift
// Central coordinator for Monitorit: loads the NDI runtime, discovers NDI
// sources on the network and remembers which one to listen to. Publishes
// state for SwiftUI / menubar observation.
//
// Playback (receiving + audio output) is not implemented yet; this is the
// app skeleton.

import Foundation
import AppKit
import Combine
import SharedKit

@MainActor
final class MonitorController: ObservableObject {

    // MARK: Persisted preferences

    private enum Keys {
        static let selectedSourceName = "selectedSourceName"
    }

    /// Full NDI name ("MACHINE (Source)") of the source to listen to.
    @Published var selectedSourceName: String? {
        didSet {
            UserDefaults.standard.set(selectedSourceName, forKey: Keys.selectedSourceName)
        }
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

    // MARK: Internals

    private let finder = NDISourceFinder()
    private var isDiscovering = false

    init() {
        self.selectedSourceName = UserDefaults.standard.string(forKey: Keys.selectedSourceName)
    }

    // MARK: Bootstrap

    func boot() {
        loadNDIRuntime()
    }

    /// Loads libndi if it isn't loaded yet and starts discovery. Safe to call
    /// again after the user installs the runtime (onboarding's "Check Again").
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
            ndiReady = true
            ndiRuntimeMissing = false
            lastError = nil
        } catch {
            ndiReady = false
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
        startDiscovery()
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

    // MARK: Shutdown

    /// Final shutdown barrier: once this returns the NDI finder is destroyed,
    /// so unloading libndi is safe.
    func shutdown() async {
        isDiscovering = false
        await finder.stop()
    }
}
