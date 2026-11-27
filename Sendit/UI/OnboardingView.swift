// OnboardingView.swift
// First-launch welcome: what Sendit does, who made it, and a short
// permission-style checklist (NDI runtime, microphone access) plus optional
// always-on settings. Everything here can also be done later; nothing blocks.

import SwiftUI
import AVFoundation

struct OnboardingView: View {
    @ObservedObject var controller: StreamingController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    let onFinish: () -> Void

    private static let ndiToolsURL = URL(string: "https://ndi.video/tools/")!
    private static let ndiSDKURL = URL(string: "https://ndi.video/sdk")!
    private static let projectURL = URL(string: "https://github.com/habovh/ndi-sendit")!
    private static let upstreamURL = URL(string: "https://github.com/R44VC0RP/ndi-bar")!

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header

            VStack(alignment: .leading, spacing: 10) {
                Text("Get ready")
                    .font(.headline)
                ndiRuntimeRow
                microphoneRow
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Always on (optional)")
                    .font(.headline)
                Toggle("Open Sendit at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))
                Toggle("Start sharing when Sendit opens", isOn: $controller.startsSharingOnLaunch)
                Text("The input only opens while someone is listening, so an always-available source doesn't keep your microphone on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Made by")
                        Link("Jordan Becker", destination: Self.projectURL)
                        Text("·  Based on")
                        Link("ndi-bar", destination: Self.upstreamURL)
                        Text("by Ryan Vogel")
                    }
                    HStack(spacing: 4) {
                        Text("NDI® is a registered trademark of Vizrt NDI AB.")
                        Link("ndi.video", destination: URL(string: "https://ndi.video")!)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)

                Spacer()

                Button(isReady ? "Get Started" : "Finish Later") {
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
            controller.refreshPermissionState()
            launchAtLogin.refresh()
        }
    }

    private var isReady: Bool {
        controller.ndiReady && controller.microphonePermissionGranted
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Sendit")
                    .font(.title.bold())
                Text("Share any audio input on your Mac — a microphone, an audio interface, a virtual device — with every NDI® receiver on your network. Sendit lives in the menu bar.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Checklist rows

    private var ndiRuntimeRow: some View {
        ChecklistRow(
            status: controller.ndiReady ? .done : .actionNeeded,
            title: "NDI Runtime",
            detail: controller.ndiReady
                ? "Installed. Sendit can announce sources on your network."
                : "Sendit needs the free NDI runtime. Install NDI Tools (or the NDI SDK), then check again."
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

    private var microphoneRow: some View {
        ChecklistRow(
            status: microphoneStatus,
            title: "Microphone Access",
            detail: microphoneDetail
        ) {
            switch controller.microphoneAuthorization {
            case .notDetermined:
                Button("Allow…") {
                    Task { await controller.requestMicrophoneAccess() }
                }
            case .denied, .restricted:
                Button("Open Privacy Settings") {
                    controller.openMicrophoneSettings()
                }
            default:
                EmptyView()
            }
        }
    }

    private var microphoneStatus: ChecklistStatus {
        switch controller.microphoneAuthorization {
        case .authorized: return .done
        case .notDetermined: return .pending
        default: return .actionNeeded
        }
    }

    private var microphoneDetail: String {
        switch controller.microphoneAuthorization {
        case .authorized:
            return "Allowed. macOS calls every audio input a microphone."
        case .notDetermined:
            return "Needed to capture any audio input. You can also allow it the first time you share."
        default:
            return "Denied. Turn Sendit on in System Settings → Privacy & Security → Microphone."
        }
    }
}

private enum ChecklistStatus {
    case done
    case pending
    case actionNeeded
}

/// One permission-style line: status badge, title, explanation, action.
private struct ChecklistRow<Action: View>: View {
    let status: ChecklistStatus
    let title: String
    let detail: String
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 28)
                .accessibilityLabel(accessibilityStatus)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            action()
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var symbol: String {
        switch status {
        case .done: return "checkmark.circle.fill"
        case .pending: return "circle.dashed"
        case .actionNeeded: return "exclamationmark.circle.fill"
        }
    }

    private var color: Color {
        switch status {
        case .done: return .green
        case .pending: return .secondary
        case .actionNeeded: return .orange
        }
    }

    private var accessibilityStatus: String {
        switch status {
        case .done: return "Done"
        case .pending: return "Not set up yet"
        case .actionNeeded: return "Action needed"
        }
    }
}
