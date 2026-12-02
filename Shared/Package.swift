// swift-tools-version: 5.10
// SharedKit: code shared by the Sendit and Monitorit menu bar apps.
//
// - NDI/: runtime loader (dlopen'd libndi), C-struct mirrors, sender
// - Update/: GitHub Releases self-updater (configured per app)
// - Lifecycle/: termination gate, launch at login
// - UI/: small SwiftUI pieces both apps' windows use
//
// Linked statically into each app. Run its tests with
// `swift test --package-path Shared` (or `make test`).

import PackageDescription

let package = Package(
    name: "SharedKit",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "SharedKit", targets: ["SharedKit"]),
    ],
    targets: [
        .target(
            name: "SharedKit",
            swiftSettings: [
                // Same bar as `make strict-concurrency` for the apps.
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .testTarget(
            name: "SharedKitTests",
            dependencies: ["SharedKit"]
        ),
    ]
)
