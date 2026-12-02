// AppDelegate.swift
// Wires lifecycle, menubar, windows and the shared MonitorController.

import Foundation
import AppKit
import SwiftUI
import SharedKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let shutdownTimeoutSeconds = 5
    private static let hasCompletedOnboardingKey = "hasCompletedOnboarding"

    let monitorController = MonitorController()
    let updateController = UpdateController(configuration: UpdateConfiguration(
        repository: "habovh/ndi-sendit-monitorit",
        // Releases are tagged monitorit-v<X.Y.Z> and ship
        // monitorit-v<X.Y.Z>.zip (make dist SCHEME=Monitorit).
        assetPrefix: "monitorit",
        productName: "Monitorit"
    ))
    let launchAtLoginController = LaunchAtLoginController()

    private var menuController: StatusMenuController?
    private var settingsWindowController: NSWindowController?
    private var onboardingWindowController: NSWindowController?
    private var terminationReplyGate = TerminationReplyGate()
    private var shutdownTask: Task<Void, Never>?
    private var shutdownWatchdogTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menubar-only app; no Dock icon, no main window.
        NSApp.setActivationPolicy(.accessory)

        menuController = StatusMenuController(
            controller: monitorController,
            updates: updateController,
            openSettings: { [weak self] in self?.showSettings() },
            openOnboarding: { [weak self] in self?.showOnboarding() }
        )

        monitorController.boot()
        updateController.startAutomaticChecks()
        if !UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey) {
            showOnboarding()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.launchAtLoginController.refresh()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationReplyGate.begin() else { return .terminateLater }

        // Destroy NDI objects before NDIlib_destroy/dlclose invalidates the
        // function pointers they use.
        shutdownTask = Task { @MainActor in
            await monitorController.shutdown()
            guard terminationReplyGate.resolve(.graceful) else { return }

            shutdownWatchdogTask?.cancel()
            shutdownWatchdogTask = nil
            NDILibrary.shared.unload()
            sender.reply(toApplicationShouldTerminate: true)
            shutdownTask = nil
        }

        // Bound quit latency; on timeout leave NDI loaded rather than unload
        // it under live objects.
        shutdownWatchdogTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(Self.shutdownTimeoutSeconds))
            } catch {
                return
            }
            guard terminationReplyGate.resolve(.timedOut) else { return }

            NSLog("[monitorit] shutdown timed out after \(Self.shutdownTimeoutSeconds)s; terminating without unloading NDI")
            sender.reply(toApplicationShouldTerminate: true)
            shutdownWatchdogTask = nil
        }
        return .terminateLater
    }

    // MARK: Settings window

    func showSettings() {
        if let wc = settingsWindowController {
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(
            controller: monitorController,
            updates: updateController,
            launchAtLogin: launchAtLoginController,
            showWelcome: { [weak self] in self?.showOnboarding() }
        ))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Monitorit Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 500, height: 560))
        window.isReleasedWhenClosed = false
        window.center()

        let wc = NSWindowController(window: window)
        settingsWindowController = wc
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Onboarding window

    func showOnboarding() {
        if let wc = onboardingWindowController {
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: OnboardingView(
            controller: monitorController,
            launchAtLogin: launchAtLoginController,
            onFinish: { [weak self] in self?.onboardingWindowController?.close() }
        ))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Welcome to Monitorit"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let wc = NSWindowController(window: window)
        onboardingWindowController = wc
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === onboardingWindowController?.window else { return }
        // Closing counts as done either way: the checklist can also be
        // handled later from the menu or Settings.
        UserDefaults.standard.set(true, forKey: Self.hasCompletedOnboardingKey)
        onboardingWindowController = nil
    }
}
