// NDIRuntimeSection.swift
// The "NDI" section of both apps' Settings: runtime status, NDI's copyright
// and trademark notices, and the license terms of the bundled runtime.
// The SDK license requires NDI's copyright notice and the runtime's license
// terms to travel with the app; keep them here.

import AppKit
import SwiftUI

public struct NDIRuntimeSection: View {
    let isReady: Bool

    public init(isReady: Bool) {
        self.isReady = isReady
    }

    public var body: some View {
        Section("NDI") {
            HStack(spacing: 8) {
                Circle()
                    .fill(isReady ? .green : .red)
                    .frame(width: 8, height: 8)
                Text(statusText)
                Spacer()
                if !isReady {
                    Link("Download SDK", destination: URL(string: "https://ndi.video/sdk")!)
                }
            }
            if let terms = NDIRuntimeNotices.termsURL {
                HStack(spacing: 12) {
                    Button("NDI Runtime License") { NSWorkspace.shared.open(terms) }
                    if let notices = NDIRuntimeNotices.thirdPartyNoticesURL {
                        Button("Third-Party Notices") { NSWorkspace.shared.open(notices) }
                    }
                }
                .buttonStyle(.link)
            }
            Text("The NDI® runtime is © Vizrt NDI AB. NDI® is a registered trademark of Vizrt NDI AB.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        guard isReady else { return "NDI runtime not found" }
        let library = NDILibrary.shared
        let origin = library.isBundledRuntime ? "bundled" : "system"
        if let version = library.runtimeVersion {
            return "NDI runtime \(version) loaded (\(origin))"
        }
        return "NDI runtime loaded (\(origin))"
    }
}

/// Notices the build copies next to the bundled runtime
/// (Contents/Resources/NDI, see scripts/embed-ndi-runtime.sh).
public enum NDIRuntimeNotices {
    public static var termsURL: URL? {
        url("LICENSE-NDI-RUNTIME")
    }

    public static var thirdPartyNoticesURL: URL? {
        url("libndi_licenses")
    }

    private static func url(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "NDI")
    }
}
