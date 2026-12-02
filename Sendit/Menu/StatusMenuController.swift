// StatusMenuController.swift
// Builds and updates the menubar popup. Re-renders on every open so we
// always show fresh audio source and connection state.

import Foundation
import AppKit
import Combine
import SharedKit

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    /// Menubar glyph: `dot.radiowaves.up.forward` driven by its variable
    /// value. The symbol has five visual levels (dot only, then one more arc
    /// lit at each of 0.25 / 0.5 / 0.75 / 1.0).
    private enum Icon {
        static let symbolName = "dot.radiowaves.up.forward"
        /// Not sharing (also error / permission states): dot only.
        static let idleValue = 0.0
        /// Source announced, nobody connected: all arcs lit.
        static let broadcastingValue = 1.0
        /// At least one receiver connected: loop through every level.
        static let listenedFrames: [Double] = [0, 0.25, 0.5, 0.75, 1.0]
        static let frameInterval: TimeInterval = 0.25
        /// The glyph is a compact square, so at the default 14 pt its ink is
        /// only ~11 pt and looks small next to wide extras like Wi-Fi. 15 pt
        /// at large scale gives ~15 pt of ink in a 19 pt image, which still
        /// fits the 22 pt menu bar.
        static var configuration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .large)
        }
        /// Shown instead of the waves while the NDI runtime is missing.
        static let unavailableSymbolName = "exclamationmark.triangle"
        /// The triangle is wide: 14 pt medium gives ~15x13 pt of ink, matching
        /// the waves' ~15x15 pt.
        static var unavailableConfiguration: NSImage.SymbolConfiguration {
            NSImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
        }
    }

    private enum IconState: Equatable {
        /// NDI runtime missing: nothing can be shared until it's installed.
        case unavailable
        case idle
        case broadcasting
        case listened
    }

    private let controller: StreamingController
    private let updates: UpdateController
    private let openSettings: () -> Void
    private let openOnboarding: () -> Void

    private let statusItem: NSStatusItem
    private var cancellables = Set<AnyCancellable>()
    private var iconImages: [Double: NSImage] = [:]
    private var iconState: IconState?
    private var animationTimer: Timer?
    private var animationFrame = 0

    init(controller: StreamingController,
         updates: UpdateController,
         openSettings: @escaping () -> Void,
         openOnboarding: @escaping () -> Void) {
        self.controller = controller
        self.updates = updates
        self.openSettings = openSettings
        self.openOnboarding = openOnboarding
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureButton()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        // React to state changes so the menubar icon updates even while open.
        controller.$isStreaming
            .combineLatest(controller.$listenerCount, controller.$sourceName, controller.$ndiRuntimeMissing)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButtonIcon() }
            .store(in: &cancellables)

        // Honor Reduce Motion live: the listened state then holds still.
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.iconState = nil
                self?.updateButtonIcon()
            }
            .store(in: &cancellables)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeft
        updateButtonIcon()
    }

    private func updateButtonIcon() {
        guard let button = statusItem.button else { return }

        let state: IconState
        switch controller.listenerCount {
        case _ where controller.ndiRuntimeMissing: state = .unavailable
        case nil: state = .idle
        case 0?: state = .broadcasting
        default: state = .listened
        }
        applyIconState(state)
        button.setAccessibilityLabel({
            switch state {
            case .unavailable: return "Sendit: NDI runtime missing"
            case .idle: return "Sendit: not sharing"
            case .broadcasting: return "Sendit: sharing, nobody listening"
            case .listened: return "Sendit: sharing, being listened to"
            }
        }())

        // Listener count next to the icon whenever the source is available,
        // including 0, so "exposed" and "being listened to" read differently.
        if let listeners = controller.listenerCount {
            button.attributedTitle = NSAttributedString(
                string: " \(listeners)",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
            )
            button.toolTip = "Sendit — sharing \(controller.ndiFullSourceName) · \(Self.listenerPhrase(listeners))"
        } else {
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = controller.ndiRuntimeMissing
                ? "Sendit — NDI runtime missing. Open the menu to set it up."
                : "Sendit — not sharing"
        }
    }

    private func applyIconState(_ state: IconState) {
        guard state != iconState else { return }
        iconState = state
        animationTimer?.invalidate()
        animationTimer = nil

        switch state {
        case .unavailable:
            let image = NSImage(systemSymbolName: Icon.unavailableSymbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(Icon.unavailableConfiguration)
            image?.isTemplate = true
            statusItem.button?.image = image
        case .idle:
            setIcon(value: Icon.idleValue)
        case .broadcasting:
            setIcon(value: Icon.broadcastingValue)
        case .listened:
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                // The listener count still tells this apart from .broadcasting.
                setIcon(value: Icon.broadcastingValue)
                return
            }
            animationFrame = 0
            setIcon(value: Icon.listenedFrames[0])
            let timer = Timer(timeInterval: Icon.frameInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.animationFrame = (self.animationFrame + 1) % Icon.listenedFrames.count
                    self.setIcon(value: Icon.listenedFrames[self.animationFrame])
                }
            }
            // .common keeps the animation running while the menu is open.
            RunLoop.main.add(timer, forMode: .common)
            animationTimer = timer
        }
    }

    private func setIcon(value: Double) {
        statusItem.button?.image = iconImage(value: value)
    }

    private func iconImage(value: Double) -> NSImage? {
        if let cached = iconImages[value] { return cached }
        guard let image = NSImage(
            systemSymbolName: Icon.symbolName,
            variableValue: value,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(Icon.configuration) else { return nil }
        image.isTemplate = true
        iconImages[value] = image
        return image
    }

    private static func listenerPhrase(_ count: Int) -> String {
        count == 1 ? "1 listener" : "\(count) listeners"
    }

    // MARK: Menu build

    func menuWillOpen(_ menu: NSMenu) {
        controller.refreshPermissionState()
        controller.refreshAudioSources()
        rebuild(menu: menu)
    }

    private func rebuild(menu: NSMenu) {
        menu.removeAllItems()

        if !controller.ndiReady {
            let item = NSMenuItem(title: "NDI runtime not loaded", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)

            let install = NSMenuItem(
                title: "Set Up NDI Runtime…",
                action: #selector(openOnboardingAction),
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
        if let status = captureStatusText {
            let item = NSMenuItem(title: status, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.indentationLevel = 1
            menu.addItem(item)
        }
        menu.addItem(.separator())

        addAudioSourceSection(to: menu)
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
            title: "Quit Sendit",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)
    }

    private func makeShareItem() -> NSMenuItem {
        var title = "Share Audio Source"
        if let listeners = controller.listenerCount {
            title += "  ·  \(Self.listenerPhrase(listeners))"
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

    /// Tells the user whether the input device is actually open.
    private var captureStatusText: String? {
        guard controller.isStreaming else { return nil }
        if let name = controller.capturingDeviceName {
            return "Input open: \(name)"
        }
        if controller.isCapturing {
            return "Input open"
        }
        return "Standby: input opens when someone listens"
    }

    private func addAudioSourceSection(to menu: NSMenu) {
        let header = NSMenuItem(title: "Audio Source", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let systemDefault = makeAudioSourceItem(
            title: "System Default",
            id: AudioSource.systemDefaultID
        )
        menu.addItem(systemDefault)

        if controller.selectedAudioSourceUnavailable {
            let unavailable = makeAudioSourceItem(
                title: "Unavailable selected source",
                id: controller.selectedAudioSourceID
            )
            unavailable.isEnabled = false
            menu.addItem(unavailable)
        }

        if controller.audioSources.isEmpty {
            let empty = NSMenuItem(title: "No audio sources detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for device in controller.audioSources {
                menu.addItem(makeAudioSourceItem(title: device.name, id: device.id))
            }
        }
    }

    private func makeAudioSourceItem(title: String, id: String) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(selectAudioSourceAction),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = id
        item.state = controller.selectedAudioSourceID == id ? .on : .off
        if id != AudioSource.systemDefaultID,
           id != controller.selectedAudioSourceID,
           controller.capturingDeviceID == id {
            // System Default resolved to this device for the open input.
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

    @objc private func selectAudioSourceAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        controller.selectAudioSource(id)
    }

    @objc private func openOnboardingAction() {
        openOnboarding()
    }

    @objc private func openPrivacySettingsAction() {
        controller.openMicrophoneSettings()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
