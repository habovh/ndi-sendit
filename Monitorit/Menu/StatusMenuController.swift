// StatusMenuController.swift
// Builds and updates Monitorit's menubar item. Re-renders on every open so
// the source list is always fresh.

import Foundation
import AppKit
import Combine
import SharedKit

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private enum Icon {
        static let listeningSymbolName = "headphones"
        static let mutedSymbolName = "headphones.slash"
        /// ~15x15.5 pt of ink, matching Sendit's menubar glyph.
        static var configuration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .medium)
        }
        /// Shown while the NDI runtime is missing.
        static let unavailableSymbolName = "exclamationmark.triangle"
        static var unavailableConfiguration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
        }
    }

    private let controller: MonitorController
    private let updates: UpdateController
    private let openSettings: () -> Void
    private let openOnboarding: () -> Void

    private let statusItem: NSStatusItem
    private lazy var updateItems = UpdateMenuItems(updates: updates)
    private var cancellables = Set<AnyCancellable>()
    private var volumeView: VolumeMenuItemView?
    private var levelTimer: Timer?

    init(controller: MonitorController,
         updates: UpdateController,
         openSettings: @escaping () -> Void,
         openOnboarding: @escaping () -> Void) {
        self.controller = controller
        self.updates = updates
        self.openSettings = openSettings
        self.openOnboarding = openOnboarding
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        statusItem.button?.imagePosition = .imageLeft
        updateButton()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        controller.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &cancellables)
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let symbol: String
        let configuration: NSImage.SymbolConfiguration
        let label: String
        if controller.ndiRuntimeMissing {
            symbol = Icon.unavailableSymbolName
            configuration = Icon.unavailableConfiguration
            label = "NDI runtime missing. Open the menu to set it up."
        } else if controller.isPlaying, let name = controller.selectedSourceName {
            symbol = controller.isMuted ? Icon.mutedSymbolName : Icon.listeningSymbolName
            configuration = Icon.configuration
            let state = controller.isSelectedSourceConnected ? "listening to" : "waiting for"
            label = "\(state) \(name)\(controller.isMuted ? " (muted)" : "")"
        } else {
            symbol = Icon.listeningSymbolName
            configuration = Icon.configuration
            label = "not listening"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        image?.isTemplate = true
        button.image = image
        // Dimmed while idle, like other inactive menu bar items.
        button.appearsDisabled = !controller.isPlaying && !controller.ndiRuntimeMissing
        button.toolTip = "Monitorit — \(label)"
        button.setAccessibilityLabel("Monitorit: \(label)")
    }

    // MARK: Menu build

    func menuWillOpen(_ menu: NSMenu) {
        controller.refreshOutputDevices()
        rebuild(menu: menu)
        startLevelUpdates()
    }

    func menuDidClose(_ menu: NSMenu) {
        levelTimer?.invalidate()
        levelTimer = nil
        volumeView = nil
    }

    private func rebuild(menu: NSMenu) {
        menu.removeAllItems()

        if controller.ndiRuntimeMissing {
            menu.addItem(disabledItem("NDI runtime not loaded"))
            menu.addItem(actionItem("Set Up NDI Runtime…", #selector(openOnboardingAction)))
            menu.addItem(.separator())
        } else if let err = controller.lastError {
            menu.addItem(disabledItem("⚠︎ \(err)"))
            menu.addItem(.separator())
        }

        addPlaybackSection(to: menu)
        menu.addItem(.separator())

        addSourcesSection(to: menu)
        menu.addItem(.separator())

        menu.addItem(makeOutputItem())
        menu.addItem(actionItem("Settings…", #selector(openSettingsAction), key: ","))
        menu.addItem(updateItems.makeItem())
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit Monitorit", #selector(quitApp), key: "q"))
    }

    private func addPlaybackSection(to menu: NSMenu) {
        let listen = actionItem("Listen", #selector(toggleListeningAction), key: "l")
        listen.state = controller.isListening ? .on : .off
        listen.isEnabled = controller.ndiReady && controller.selectedSourceName != nil
        menu.addItem(listen)

        guard controller.isPlaying, let name = controller.selectedSourceName else {
            if controller.selectedSourceName == nil {
                let hint = disabledItem("Pick a source below")
                hint.indentationLevel = 1
                menu.addItem(hint)
            }
            return
        }

        let status = disabledItem(controller.isSelectedSourceConnected ? "Playing \(NDISource(name: name).sourceName)" : "Waiting for \(NDISource(name: name).sourceName)…")
        status.indentationLevel = 1
        menu.addItem(status)

        let volumeItem = NSMenuItem()
        let view = VolumeMenuItemView(volume: controller.volume(for: name)) { [weak self] volume in
            self?.controller.setVolume(volume, for: name)
        }
        volumeItem.view = view
        volumeView = view
        menu.addItem(volumeItem)

        let mute = actionItem("Mute", #selector(toggleMuteAction), key: "m")
        mute.state = controller.isMuted ? .on : .off
        menu.addItem(mute)
    }

    private func addSourcesSection(to menu: NSMenu) {
        menu.addItem(disabledItem("NDI Sources"))
        guard controller.ndiReady else { return }

        if controller.selectedSourceUnavailable, let name = controller.selectedSourceName {
            let item = disabledItem("\(name) (not on the network)")
            item.state = .on
            item.indentationLevel = 1
            menu.addItem(item)
        }

        if controller.sources.isEmpty {
            let item = disabledItem(controller.isSearching ? "Searching…" : "No sources found")
            item.indentationLevel = 1
            menu.addItem(item)
            return
        }

        for group in controller.sourcesByMachine {
            let header = disabledItem(group.machine)
            header.indentationLevel = 1
            menu.addItem(header)
            for source in group.sources {
                let item = actionItem(source.sourceName, #selector(selectSourceAction))
                item.representedObject = source
                item.state = controller.selectedSourceName == source.name ? .on : .off
                item.indentationLevel = 2
                item.toolTip = source.name
                menu.addItem(item)
            }
        }
    }

    private func makeOutputItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let systemDefault = actionItem("System Default", #selector(selectOutputAction))
        systemDefault.representedObject = nil
        systemDefault.state = controller.outputDeviceUID == nil ? .on : .off
        submenu.addItem(systemDefault)

        if let uid = controller.outputDeviceUID,
           !controller.outputDevices.contains(where: { $0.uid == uid }) {
            let missing = disabledItem("Unavailable device")
            missing.state = .on
            submenu.addItem(missing)
        }
        submenu.addItem(.separator())
        for device in controller.outputDevices {
            let deviceItem = actionItem(device.name, #selector(selectOutputAction))
            deviceItem.representedObject = device.uid
            deviceItem.state = controller.outputDeviceUID == device.uid ? .on : .off
            submenu.addItem(deviceItem)
        }
        item.submenu = submenu
        return item
    }

    private func startLevelUpdates() {
        levelTimer?.invalidate()
        guard volumeView != nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let view = self.volumeView, let name = self.controller.selectedSourceName else { return }
                view.showLevel(self.controller.takePeak(for: name))
            }
        }
        // .common keeps it running while the menu is tracking.
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: Actions

    @objc private func toggleListeningAction() {
        controller.isListening.toggle()
    }

    @objc private func toggleMuteAction() {
        controller.isMuted.toggle()
    }

    @objc private func selectSourceAction(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? NDISource else { return }
        controller.toggleSelection(source)
    }

    @objc private func selectOutputAction(_ sender: NSMenuItem) {
        controller.outputDeviceUID = sender.representedObject as? String
    }

    @objc private func openSettingsAction() {
        openSettings()
    }

    @objc private func openOnboardingAction() {
        openOnboarding()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
