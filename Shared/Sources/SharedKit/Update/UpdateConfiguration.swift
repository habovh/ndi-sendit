// UpdateConfiguration.swift
// Per-app settings for the shared self-updater.

import Foundation

public struct UpdateConfiguration: Equatable, Sendable {
    /// GitHub "owner/name" whose `releases/latest` is checked.
    public let repository: String
    /// Release asset prefix: updates are `<assetPrefix>-v<X.Y.Z>.zip`
    /// (+ `.sha256`), matching the Makefile's `make dist` output.
    public let assetPrefix: String
    /// Product name sent in the User-Agent header.
    public let productName: String

    public init(repository: String, assetPrefix: String, productName: String) {
        self.repository = repository
        self.assetPrefix = assetPrefix
        self.productName = productName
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
