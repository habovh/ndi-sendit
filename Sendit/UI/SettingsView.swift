// SettingsView.swift
// Minimal preferences UI. Exposed via the Settings scene in SenditApp.

import SwiftUI
import SharedKit

struct SettingsView: View {
    @ObservedObject var controller: StreamingController
    @ObservedObject var updates: UpdateController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    var showWelcome: () -> Void = {}

    var body: some View {
        let sourceSelection = Binding<String>(
            get: { controller.selectedAudioSourceID },
            set: { controller.selectAudioSource($0) }
        )

        Form {
            Section("General") {
                Toggle("Open at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))
                .help("Starts Sendit in the menu bar when you log in.")

                Toggle("Start sharing when Sendit opens", isOn: $controller.startsSharingOnLaunch)
                    .help("Announces the NDI source right after launch, so the audio is available without opening the menu.")

                if launchAtLogin.requiresApproval {
                    HStack(spacing: 8) {
                        Text("Allow Sendit in Login Items to finish enabling this.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items") {
                            launchAtLogin.openLoginItemsSettings()
                        }
                    }
                }
                if let error = launchAtLogin.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button("Show Welcome Guide…") {
                    showWelcome()
                }
            }

            Section("NDI source") {
                TextField(
                    "Source name",
                    text: $controller.sourceName,
                    prompt: Text(StreamingController.defaultSourceName)
                )
                .textFieldStyle(.roundedBorder)
                .help("Leave empty to use \"\(StreamingController.defaultSourceName)\". Renaming a running source makes receivers select it again.")
                Text("Receivers list it as \"\(controller.ndiFullSourceName)\". NDI always puts your Mac's network name in front of the source name.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Audio source") {
                Picker("Input", selection: sourceSelection) {
                    Text("System Default").tag(AudioSource.systemDefaultID)
                    if controller.selectedAudioSourceUnavailable {
                        Text("Unavailable selected source").tag(controller.selectedAudioSourceID)
                    }
                    ForEach(controller.audioSources) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .help("Any audio input macOS sees — microphones, audio interfaces, virtual devices. A running source switches after the change settles.")

                Toggle("Share audio source", isOn: Binding(
                    get: { controller.isStreaming },
                    set: { _ in controller.toggleStreaming() }
                ))
                .disabled(!controller.ndiReady || controller.microphonePermissionDenied)

                Toggle("Open input only while someone is listening", isOn: $controller.capturesOnDemand)
                    .help("The NDI source stays visible on the network, but the audio device is opened only while at least one receiver is connected, and closed a few seconds after the last one leaves.")
                Text(controller.capturesOnDemand
                     ? "macOS's microphone indicator appears only while someone is listening. The first second of audio may be lost while the input opens."
                     : "The input stays open the whole time the source is shared, so audio is ready the instant a receiver connects.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if controller.selectedAudioSourceUnavailable {
                    Text("The selected audio source is not connected. Choose another input or System Default.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if controller.microphonePermissionDenied {
                    HStack(spacing: 8) {
                        Text("Microphone access is denied.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Privacy Settings") {
                            controller.openMicrophoneSettings()
                        }
                    }
                } else if !controller.microphonePermissionGranted {
                    Text("macOS asks for microphone access the first time you start sharing.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $updates.automaticChecksEnabled)
                    .help("Checks the GitHub releases feed once a day.")

                HStack(spacing: 8) {
                    Text(updateStatusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    switch updates.phase {
                    case .available(let update):
                        Button("Install \(update.tagName)") {
                            updates.installAvailableUpdate()
                        }
                    case .checking, .installing:
                        ProgressView()
                            .controlSize(.small)
                    case .idle, .upToDate, .failed:
                        Button("Check Now") {
                            Task { await updates.checkForUpdates(userInitiated: true) }
                        }
                    }
                }
            }

            Section("NDI") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(controller.ndiReady ? .green : .red)
                        .frame(width: 8, height: 8)
                    Text(controller.ndiReady ? "NDI runtime loaded" : "NDI runtime not found")
                    Spacer()
                    if !controller.ndiReady {
                        Link("Download SDK", destination: URL(string: "https://ndi.video/sdk")!)
                    }
                }
                Text("NDI® is a registered trademark of Vizrt NDI AB.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        // The grouped Form is its own scroll view with built-in insets; any
        // outer padding clips scrolled content short of the window edges.
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 420)
        .onAppear {
            launchAtLogin.refresh()
            controller.refreshPermissionState()
            controller.refreshAudioSources()
        }
    }

    private var updateStatusText: String {
        switch updates.phase {
        case .idle:
            return "Version \(updates.currentVersionString)"
        case .checking:
            return "Checking for updates…"
        case .upToDate:
            return "Version \(updates.currentVersionString) — up to date"
        case .available(let update):
            return "Update available: \(update.tagName) (current \(updates.currentVersionString))"
        case .installing(let status):
            return status
        case .failed(let message):
            return message
        }
    }
}
