// SettingsView.swift
// Monitorit preferences. Exposed via the Settings scene and the menu.

import SwiftUI
import SharedKit

struct SettingsView: View {
    @ObservedObject var controller: MonitorController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    var showWelcome: () -> Void = {}

    var body: some View {
        let selection = Binding<String>(
            get: { controller.selectedSourceName ?? "" },
            set: { controller.selectedSourceName = $0.isEmpty ? nil : $0 }
        )

        Form {
            Section("General") {
                Toggle("Open at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))
                .help("Starts Monitorit in the menu bar when you log in.")

                if launchAtLogin.requiresApproval {
                    HStack(spacing: 8) {
                        Text("Allow Monitorit in Login Items to finish enabling this.")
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
                Picker("Listen to", selection: selection) {
                    Text("None").tag("")
                    if controller.selectedSourceUnavailable, let name = controller.selectedSourceName {
                        Text("\(name) (not on the network)").tag(name)
                    }
                    ForEach(controller.sources) { source in
                        Text(source.name).tag(source.name)
                    }
                }
                .disabled(!controller.ndiReady)

                Text(sourceFootnote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("NDI") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(controller.ndiReady ? .green : .red)
                        .frame(width: 8, height: 8)
                    Text(controller.ndiReady ? "NDI runtime loaded" : "NDI runtime not found")
                    Spacer()
                    if !controller.ndiReady {
                        Link("Get NDI Tools", destination: URL(string: "https://ndi.video/tools/")!)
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
        .frame(minWidth: 460, minHeight: 360)
        .onAppear {
            launchAtLogin.refresh()
        }
    }

    private var sourceFootnote: String {
        if !controller.ndiReady {
            return "Install the NDI runtime to see sources on your network."
        }
        if controller.isSearching {
            return "Looking for NDI sources on your network…"
        }
        if controller.sources.isEmpty {
            return "No NDI sources found. Make sure the sender is on the same network."
        }
        return "Sources appear as \"MACHINE (Source name)\". Listening arrives in a later build."
    }
}
