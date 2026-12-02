// UpdatesSection.swift
// The "Updates" section both apps show in Settings.

import SwiftUI

public struct UpdatesSection: View {
    @ObservedObject var updates: UpdateController

    public init(updates: UpdateController) {
        self.updates = updates
    }

    public var body: some View {
        Section("Updates") {
            Picker("Check for updates", selection: $updates.checkFrequency) {
                ForEach(UpdateCheckFrequency.allCases) { frequency in
                    Text(frequency.title).tag(frequency)
                }
            }
            .help("How often to check GitHub for a new release. Every release updates both Sendit and Monitorit, even when only one of them changed.")

            HStack(spacing: 8) {
                Text(updates.statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                switch updates.phase {
                case .available(let update):
                    Button("Install \(update.version.description)") {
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
    }
}

extension UpdateController {
    /// One-line status for Settings.
    public var statusText: String {
        switch phase {
        case .idle:
            return "Version \(currentVersionString)"
        case .checking:
            return "Checking for updates…"
        case .upToDate:
            return "Version \(currentVersionString) — up to date"
        case .available(let update):
            return "Update available: \(update.version) (current \(currentVersionString))"
        case .installing(let status):
            return status
        case .failed(let message):
            return message
        }
    }
}
