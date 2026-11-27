// SettingsView.swift
// Minimal preferences UI. Exposed via the Settings scene in NDIBarApp.

import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: StreamingController
    @ObservedObject var updates: UpdateController

    var body: some View {
        let microphoneSelection = Binding<String>(
            get: { controller.selectedMicrophoneDeviceID },
            set: { controller.selectMicrophoneDevice($0) }
        )

        Form {
            Section("NDI source") {
                TextField("Source prefix", text: $controller.sourcePrefix)
                    .textFieldStyle(.roundedBorder)
                Text("The microphone appears as \"\(controller.ndiSourceName)\" on the network.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Microphone") {
                Picker("Input", selection: microphoneSelection) {
                    Text("System Default").tag(MicrophoneDevice.systemDefaultID)
                    if controller.selectedMicrophoneDeviceUnavailable {
                        Text("Unavailable selected microphone").tag(controller.selectedMicrophoneDeviceID)
                    }
                    ForEach(controller.microphoneDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .help("Audio input broadcast over NDI. A running source switches after the change settles.")

                Toggle("Share microphone", isOn: Binding(
                    get: { controller.isStreaming },
                    set: { _ in controller.toggleStreaming() }
                ))
                .disabled(!controller.ndiReady || controller.microphonePermissionDenied)

                if controller.selectedMicrophoneDeviceUnavailable {
                    Text("The selected microphone is not connected. Choose another input or System Default.")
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
        .formStyle(.grouped)
        .padding()
        .frame(minWidth: 460, minHeight: 420)
        .onAppear {
            controller.refreshPermissionState()
            controller.refreshMicrophones()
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
