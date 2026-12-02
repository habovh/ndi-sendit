// OnboardingView.swift
// First-launch welcome: what Monitorit does, who made it, and a short
// checklist (NDI runtime) plus the optional launch-at-login setting.
// Nothing here blocks; everything can also be done later.

import SwiftUI
import SharedKit

struct OnboardingView: View {
    @ObservedObject var controller: MonitorController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    let onFinish: () -> Void

    private static let ndiToolsURL = URL(string: "https://ndi.video/tools/")!
    private static let ndiSDKURL = URL(string: "https://ndi.video/sdk")!
    private static let projectURL = URL(string: "https://github.com/habovh/ndi-sendit-monitorit")!

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header

            VStack(alignment: .leading, spacing: 10) {
                Text("Get ready")
                    .font(.headline)
                ChecklistRow(
                    status: controller.ndiReady ? .done : .actionNeeded,
                    title: "NDI Runtime",
                    detail: controller.ndiReady
                        ? "Installed. Monitorit can find sources on your network."
                        : "Monitorit needs the free NDI runtime. Install NDI Tools (or the NDI SDK), then check again."
                ) {
                    if !controller.ndiReady {
                        HStack(spacing: 8) {
                            Link("Get NDI Tools", destination: Self.ndiToolsURL)
                                .help("NDI Tools for macOS includes the NDI runtime. The NDI SDK at \(Self.ndiSDKURL.absoluteString) works too.")
                            Button("Check Again") {
                                controller.loadNDIRuntime()
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Always on (optional)")
                    .font(.headline)
                Toggle("Open Monitorit at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))
            }

            Divider()

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Made by")
                        Link("Jordan Becker", destination: Self.projectURL)
                        Text("·  Sister app of Sendit")
                    }
                    HStack(spacing: 4) {
                        Text("NDI® is a registered trademark of Vizrt NDI AB.")
                        Link("ndi.video", destination: URL(string: "https://ndi.video")!)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)

                Spacer()

                Button(controller.ndiReady ? "Get Started" : "Finish Later") {
                    onFinish()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
            }
        }
        .padding(28)
        .frame(width: 520)
        .onAppear {
            controller.loadNDIRuntime()
            launchAtLogin.refresh()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Monitorit")
                    .font(.title.bold())
                Text("Listen to the audio of any NDI® source on your network, right from the menu bar.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
