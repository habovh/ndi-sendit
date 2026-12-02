// AppDelegate.swift
// Wires lifecycle, permissions, menubar, and the shared StreamingController.

import Foundation
import AppKit
import SwiftUI
import SharedKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let shutdownTimeoutSeconds = 10
    private static let hasCompletedOnboardingKey = "hasCompletedOnboarding"

    let streamingController = StreamingController()
    let updateController = UpdateController(configuration: UpdateConfiguration(
        repository: "habovh/ndi-sendit-monitorit",
        // Must match the Makefile's ZIP_NAME (sendit-v<X.Y.Z>.zip).
        assetPrefix: "sendit",
        productName: "Sendit"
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
            controller: streamingController,
            updates: updateController,
            openSettings: { [weak self] in self?.showSettings() },
            openOnboarding: { [weak self] in self?.showOnboarding() }
        )

        Task { @MainActor in
            await streamingController.boot()
            if !UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey) {
                showOnboarding()
            }
        }
        updateController.startAutomaticChecks()

        // If the user toggles our permission in Settings and we become
        // active again (e.g. after clicking us in the dock or Settings),
        // re-evaluate TCC so the menu reflects reality without a relaunch.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.streamingController.refreshPermissionState()
                self?.streamingController.refreshAudioSources()
                self?.launchAtLoginController.refresh()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationReplyGate.begin() else { return .terminateLater }

        // AppKit termination is synchronous by default. Delay it until the
        // async capture stop barrier has drained callbacks and released senders;
        // only then may NDIlib_destroy/dlclose invalidate function pointers.
        shutdownTask = Task { @MainActor in
            await streamingController.shutdown()
            guard terminationReplyGate.resolve(.graceful) else { return }

            shutdownWatchdogTask?.cancel()
            shutdownWatchdogTask = nil
            NDILibrary.shared.unload()
            sender.reply(toApplicationShouldTerminate: true)
            shutdownTask = nil
        }

        // Capture teardown waits on OS callbacks that can theoretically never
        // resume.
        // Bound quit latency, but on timeout deliberately leave NDI loaded:
        // callbacks/senders may still exist and process teardown is the only
        // safe cleanup mechanism available at that point.
        shutdownWatchdogTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(Self.shutdownTimeoutSeconds))
            } catch {
                return
            }
            guard terminationReplyGate.resolve(.timedOut) else { return }

            NSLog("[sendit] shutdown timed out after \(Self.shutdownTimeoutSeconds)s; terminating without destroying or unloading NDI")
            sender.reply(toApplicationShouldTerminate: true)
            shutdownWatchdogTask = nil
        }
        return .terminateLater
    }

    // MARK: Settings window

    private func showSettings() {
        if let wc = settingsWindowController {
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(
            controller: streamingController,
            updates: updateController,
            launchAtLogin: launchAtLoginController,
            showWelcome: { [weak self] in self?.showOnboarding() }
        ))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Sendit Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 500, height: 560))
        window.isReleasedWhenClosed = false
        window.center()

        let wc = NSWindowController(window: window)
        self.settingsWindowController = wc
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
            controller: streamingController,
            launchAtLogin: launchAtLoginController,
            onFinish: { [weak self] in self?.onboardingWindowController?.close() }
        ))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Welcome to Sendit"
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
        // Closing counts as done either way: everything on the checklist can
        // also be handled later from the menu or Settings.
        UserDefaults.standard.set(true, forKey: Self.hasCompletedOnboardingKey)
        onboardingWindowController = nil
    }
}
