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
        static let idleSymbolName = "headphones"
        /// ~15x15.5 pt of ink, matching Sendit's menubar glyph.
        static var idleConfiguration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .medium)
        }
        /// Shown while the NDI runtime is missing.
        static let unavailableSymbolName = "exclamationmark.triangle"
        static var unavailableConfiguration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
        }
    }

    private let controller: MonitorController
    private let openSettings: () -> Void
    private let openOnboarding: () -> Void

    private let statusItem: NSStatusItem
    private var cancellables = Set<AnyCancellable>()

    init(controller: MonitorController,
         openSettings: @escaping () -> Void,
         openOnboarding: @escaping () -> Void) {
        self.controller = controller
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

        controller.$ndiRuntimeMissing
            .combineLatest(controller.$selectedSourceName)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &cancellables)
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let missing = controller.ndiRuntimeMissing
        let image = NSImage(
            systemSymbolName: missing ? Icon.unavailableSymbolName : Icon.idleSymbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(missing ? Icon.unavailableConfiguration : Icon.idleConfiguration)
        image?.isTemplate = true
        button.image = image
        if missing {
            button.toolTip = "Monitorit — NDI runtime missing. Open the menu to set it up."
            button.setAccessibilityLabel("Monitorit: NDI runtime missing")
        } else if let name = controller.selectedSourceName {
            button.toolTip = "Monitorit — \(name)"
            button.setAccessibilityLabel("Monitorit: \(name) selected")
        } else {
            button.toolTip = "Monitorit — no source selected"
            button.setAccessibilityLabel("Monitorit: no source selected")
        }
    }

    // MARK: Menu build

    func menuWillOpen(_ menu: NSMenu) {
        rebuild(menu: menu)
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

        addSourcesSection(to: menu)
        menu.addItem(.separator())

        // Placeholder until playback lands.
        menu.addItem(disabledItem("Listening isn't available yet"))
        menu.addItem(.separator())

        menu.addItem(actionItem("Settings…", #selector(openSettingsAction), key: ","))
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit Monitorit", #selector(quitApp), key: "q"))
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

    @objc private func selectSourceAction(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? NDISource else { return }
        controller.toggleSelection(source)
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
