// LaunchAtLoginController.swift
// Registers the app as a login item via SMAppService (macOS 13+). The system
// login-item database is the source of truth — nothing is mirrored into
// UserDefaults, so the toggle stays correct if the user changes it in
// System Settings → General → Login Items.

import Foundation
import ServiceManagement

@MainActor
final class LaunchAtLoginController: ObservableObject {
    @Published private(set) var status: SMAppService.Status = SMAppService.mainApp.status
    @Published private(set) var lastError: String?

    /// Registered, whether or not the user still has to approve it.
    var isEnabled: Bool {
        status == .enabled || status == .requiresApproval
    }

    /// Registered but disabled in System Settings → Login Items.
    var requiresApproval: Bool {
        status == .requiresApproval
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
        } catch {
            NSLog("[ndi-bar] launch at login \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)")
            lastError = error.localizedDescription
        }
        refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
