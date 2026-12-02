// ChecklistRow.swift
// Permission-style checklist line used by the apps' onboarding windows:
// status badge, title, explanation, and an optional action.

import SwiftUI

public enum ChecklistStatus: Equatable, Sendable {
    case done
    case pending
    case actionNeeded
}

/// One permission-style line: status badge, title, explanation, action.
public struct ChecklistRow<Action: View>: View {
    let status: ChecklistStatus
    let title: String
    let detail: String
    let action: () -> Action

    public init(
        status: ChecklistStatus,
        title: String,
        detail: String,
        @ViewBuilder action: @escaping () -> Action
    ) {
        self.status = status
        self.title = title
        self.detail = detail
        self.action = action
    }

    public var body: some View {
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
