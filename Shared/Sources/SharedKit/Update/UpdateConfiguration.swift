// UpdateConfiguration.swift
// Per-app settings for the shared self-updater.

import Foundation

public struct UpdateConfiguration: Equatable, Sendable {
    /// GitHub "owner/name" whose releases are checked.
    public let repository: String
    /// Per-app archive prefix. Every release is tagged `v<X.Y.Z>` and ships
    /// one archive per app, `<assetPrefix>-v<X.Y.Z>.zip` (+ `.sha256`),
    /// matching `make dist` / `make publish`.
    public let assetPrefix: String
    /// Product name sent in the User-Agent header.
    public let productName: String

    public init(repository: String, assetPrefix: String, productName: String) {
        self.repository = repository
        self.assetPrefix = assetPrefix
        self.productName = productName
    }

    /// Version encoded in a release tag (`v1.2.3`), or nil when the tag
    /// isn't a release tag.
    static func version(fromTag tag: String) -> SemanticVersion? {
        guard tag.hasPrefix("v") else { return nil }
        return SemanticVersion(String(tag.dropFirst()))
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
