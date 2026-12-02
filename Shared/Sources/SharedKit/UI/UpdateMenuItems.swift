// UpdateMenuItems.swift
// Builds the "Check for Updates… / Install Update…" menu item both apps'
// menubar menus show. Keep one instance alive (menu item targets are weak).

import AppKit

@MainActor
public final class UpdateMenuItems: NSObject {
    private let updates: UpdateController

    public init(updates: UpdateController) {
        self.updates = updates
    }

    /// A fresh item reflecting the updater's current phase.
    public func makeItem() -> NSMenuItem {
        switch updates.phase {
        case .available(let update):
            return actionItem("Install Update \(update.version)…", #selector(install))
        case .installing(let status):
            return disabledItem(status)
        case .checking:
            return disabledItem("Checking for Updates…")
        case .idle, .upToDate, .failed:
            return actionItem("Check for Updates…", #selector(check))
        }
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func check() {
        Task { await updates.checkForUpdates(userInitiated: true) }
    }

    @objc private func install() {
        updates.installAvailableUpdate()
    }
}
