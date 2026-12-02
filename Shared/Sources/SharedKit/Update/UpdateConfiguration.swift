// UpdateConfiguration.swift
// Per-app settings for the shared self-updater.

import Foundation

public struct UpdateConfiguration: Equatable, Sendable {
    /// GitHub "owner/name" whose releases are checked.
    public let repository: String
    /// Per-app prefix. Releases are tagged `<assetPrefix>-v<X.Y.Z>` and ship
    /// `<assetPrefix>-v<X.Y.Z>.zip` (+ `.sha256`), matching `make dist` /
    /// `make publish`. Several apps can share one repository this way.
    public let assetPrefix: String
    /// Product name sent in the User-Agent header.
    public let productName: String

    public init(repository: String, assetPrefix: String, productName: String) {
        self.repository = repository
        self.assetPrefix = assetPrefix
        self.productName = productName
    }

    /// Release tag prefix, e.g. `sendit-v` for `sendit-v1.2.3`.
    var tagPrefix: String {
        "\(assetPrefix)-v"
    }

    /// Version encoded in one of this app's release tags, or nil when the
    /// tag belongs to another app (or isn't a release tag).
    func version(fromTag tag: String) -> SemanticVersion? {
        guard tag.hasPrefix(tagPrefix) else { return nil }
        return SemanticVersion(String(tag.dropFirst(tagPrefix.count)))
    }

    /// Canonical archive name for a version, e.g. `sendit-v1.2.3.zip`.
    func zipAssetName(for version: SemanticVersion) -> String {
        "\(assetPrefix)-v\(version).zip"
    }

    /// Name prefix for the previous bundle parked during an in-place swap.
    var staleBundlePrefix: String {
        ".\(assetPrefix)-old-"
    }
}
