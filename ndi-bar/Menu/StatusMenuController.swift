// StatusMenuController.swift
// Builds and updates the menubar popup. Re-renders on every open so we
// always show fresh microphone and connection state.

import Foundation
import AppKit
import Combine

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private enum Icon {
        // SF Symbols 6 (macOS 15) renamed "mic" to "microphone". Fall back to
        // the older names so the icon still renders on macOS 14.
        static let idle = ["microphone.badge.xmark", "mic.badge.xmark", "mic.slash"]
        static let streaming = ["waveform.badge.microphone", "waveform.badge.mic"]
    }

    private let controller: StreamingController
    private let updates: UpdateController
    private let openSettings: () -> Void

    private let statusItem: NSStatusItem
    private var cancellables = Set<AnyCancellable>()

    init(controller: StreamingController,
         updates: UpdateController,
         openSettings: @escaping () -> Void) {
        self.controller = controller
        self.updates = updates
        self.openSettings = openSettings
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureButton()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        // React to state changes so the menubar icon updates even while open.
        controller.$isStreaming
            .combineLatest(controller.$sourcePrefix)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButtonIcon() }
            .store(in: &cancellables)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeft
        updateButtonIcon()
    }

    private func updateButtonIcon() {
        guard let button = statusItem.button else { return }
        let streaming = controller.isStreaming
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let description = streaming ? "ndi-bar: sharing microphone" : "ndi-bar: not sharing"
        let image = (streaming ? Icon.streaming : Icon.idle)
            .lazy
            .compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: description) }
            .first?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image
        button.toolTip = streaming ? "ndi-bar — sharing \(controller.ndiSourceName)" : "ndi-bar — not sharing"
    }

    // MARK: Menu build

    func menuWillOpen(_ menu: NSMenu) {
        controller.refreshPermissionState()
        controller.refreshMicrophones()
        rebuild(menu: menu)
    }

    private func rebuild(menu: NSMenu) {
        menu.removeAllItems()

        if !controller.ndiReady {
            let item = NSMenuItem(title: "NDI runtime not loaded", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)

            let install = NSMenuItem(
                title: "Download NDI SDK…",
                action: #selector(openNDIDownload),
                keyEquivalent: ""
            )
            install.target = self
            menu.addItem(install)

            menu.addItem(.separator())
        }

        if controller.microphonePermissionDenied {
            let header = NSMenuItem(title: "Microphone access denied", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let openSys = NSMenuItem(
                title: "Open Privacy Settings…",
                action: #selector(openPrivacySettingsAction),
                keyEquivalent: ""
            )
            openSys.target = self
            menu.addItem(openSys)

            menu.addItem(.separator())
        } else if let err = controller.lastError {
            let item = NSMenuItem(title: "⚠︎ \(err)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(.separator())
        }

        menu.addItem(makeShareItem())
        menu.addItem(.separator())

        addMicrophoneSection(to: menu)
        menu.addItem(.separator())

        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettingsAction),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)

        addUpdateItem(to: menu)

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit ndi-bar",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)
    }

    private func makeShareItem() -> NSMenuItem {
        var title = "Share Microphone"
        if controller.isStreaming {
            switch controller.viewerCount {
            case ..<0: break
            case 0:  title += "  ·  broadcasting"
            case 1:  title += "  ·  1 listener"
            default: title += "  ·  \(controller.viewerCount) listeners"
            }
        }
        let item = NSMenuItem(
            title: title,
            action: #selector(toggleStreamingAction),
            keyEquivalent: ""
        )
        item.target = self
        item.state = controller.isStreaming ? .on : .off
        item.isEnabled = controller.ndiReady && !controller.microphonePermissionDenied
        return item
    }

    private func addMicrophoneSection(to menu: NSMenu) {
        let header = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let systemDefault = makeMicrophoneItem(
            title: "System Default",
            id: MicrophoneDevice.systemDefaultID
        )
        menu.addItem(systemDefault)

        if controller.selectedMicrophoneDeviceUnavailable {
            let unavailable = makeMicrophoneItem(
                title: "Unavailable selected microphone",
                id: controller.selectedMicrophoneDeviceID
            )
            unavailable.isEnabled = false
            menu.addItem(unavailable)
        }

        if controller.microphoneDevices.isEmpty {
            let empty = NSMenuItem(title: "No microphones detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for device in controller.microphoneDevices {
                menu.addItem(makeMicrophoneItem(title: device.name, id: device.id))
            }
        }
    }

    private func makeMicrophoneItem(title: String, id: String) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(selectMicrophoneAction),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = id
        item.state = controller.selectedMicrophoneDeviceID == id ? .on : .off
        if controller.isStreaming,
           id != MicrophoneDevice.systemDefaultID,
           id != controller.selectedMicrophoneDeviceID,
           controller.activeMicrophoneDeviceID == id {
            // System Default resolved to this device for the running source.
            item.state = .mixed
        }
        return item
    }

    private func addUpdateItem(to menu: NSMenu) {
        switch updates.phase {
        case .available(let update):
            let item = NSMenuItem(
                title: "Install Update \(update.tagName)…",
                action: #selector(installUpdateAction),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        case .installing(let status):
            let item = NSMenuItem(title: status, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        case .checking:
            let item = NSMenuItem(title: "Checking for Updates…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        case .idle, .upToDate, .failed:
            let item = NSMenuItem(
                title: "Check for Updates…",
                action: #selector(checkForUpdatesAction),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
    }

    // MARK: Actions

    @objc private func checkForUpdatesAction() {
        Task { await updates.checkForUpdates(userInitiated: true) }
    }

    @objc private func installUpdateAction() {
        updates.installAvailableUpdate()
    }

    @objc private func toggleStreamingAction() {
        controller.toggleStreaming()
    }

    @objc private func openSettingsAction() {
        openSettings()
    }

    @objc private func selectMicrophoneAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        controller.selectMicrophoneDevice(id)
    }

    @objc private func openNDIDownload() {
        if let url = URL(string: "https://ndi.video/sdk") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openPrivacySettingsAction() {
        controller.openMicrophoneSettings()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
