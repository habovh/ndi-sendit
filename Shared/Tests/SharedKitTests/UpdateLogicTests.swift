import XCTest
@testable import SharedKit

final class UpdateLogicTests: XCTestCase {

    /// Sendit's real values, so asset-name expectations match `make dist`.
    private static let configuration = UpdateConfiguration(
        repository: "habovh/ndi-sendit-monitorit",
        assetPrefix: "sendit",
        productName: "Sendit"
    )

    func testConfigurationDerivesAssetAndParkedBundleNames() {
        XCTAssertEqual(Self.configuration.zipAssetName(for: SemanticVersion("1.2.3")!), "sendit-v1.2.3.zip")
        XCTAssertEqual(Self.configuration.staleBundlePrefix, ".sendit-old-")
    }

    // MARK: SemanticVersion

    func testSemanticVersionParsesPlainAndPrefixedTags() {
        XCTAssertEqual(SemanticVersion("0.2.1"), SemanticVersion(major: 0, minor: 2, patch: 1))
        XCTAssertEqual(SemanticVersion("v1.10.3"), SemanticVersion(major: 1, minor: 10, patch: 3))
        XCTAssertEqual(SemanticVersion(" v0.3.0\n"), SemanticVersion(major: 0, minor: 3, patch: 0))
    }

    func testSemanticVersionRejectsNonSemverInput() {
        XCTAssertNil(SemanticVersion("0.3"))
        XCTAssertNil(SemanticVersion("0.3.0.1"))
        XCTAssertNil(SemanticVersion("0.3.0-beta"))
        XCTAssertNil(SemanticVersion("abc"))
        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("1.-2.3"))
    }

    func testSemanticVersionOrdersNumericallyNotLexically() {
        XCTAssertLessThan(SemanticVersion("0.2.1")!, SemanticVersion("0.10.0")!)
        XCTAssertLessThan(SemanticVersion("0.9.9")!, SemanticVersion("1.0.0")!)
        XCTAssertLessThan(SemanticVersion("1.0.0")!, SemanticVersion("1.0.1")!)
        XCTAssertFalse(SemanticVersion("1.0.0")! < SemanticVersion("1.0.0")!)
    }

    // MARK: Release → AvailableUpdate

    private func release(
        tag: String,
        draft: Bool = false,
        prerelease: Bool = false,
        assetNames: [String]
    ) -> UpdateReleaseInfo {
        UpdateReleaseInfo(
            tagName: tag,
            htmlURL: URL(string: "https://github.com/habovh/ndi-sendit-monitorit/releases/tag/\(tag)")!,
            draft: draft,
            prerelease: prerelease,
            assets: assetNames.map {
                UpdateReleaseInfo.Asset(
                    name: $0,
                    browserDownloadURL: URL(string: "https://example.com/\($0)")!
                )
            }
        )
    }

    func testNewerReleaseWithCanonicalAssetsIsInstallable() {
        let update = UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.0", assetNames: ["sendit-v0.3.0.zip", "sendit-v0.3.0.zip.sha256"]),
            currentVersion: SemanticVersion("0.2.1")!,
            configuration: Self.configuration
        )

        XCTAssertEqual(update?.version, SemanticVersion("0.3.0"))
        XCTAssertEqual(update?.zipAssetName, "sendit-v0.3.0.zip")
        XCTAssertNotNil(update?.checksumAssetURL)
    }

    func testOlderEqualDraftAndPrereleaseAreNotOffered() {
        let current = SemanticVersion("0.3.0")!
        let assets = ["sendit-v0.3.1.zip"]

        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.2.1", assetNames: ["sendit-v0.2.1.zip"]),
            currentVersion: current,
            configuration: Self.configuration
        ))
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.0", assetNames: ["sendit-v0.3.0.zip"]),
            currentVersion: current,
            configuration: Self.configuration
        ))
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.1", draft: true, assetNames: assets),
            currentVersion: current,
            configuration: Self.configuration
        ))
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.1", prerelease: true, assetNames: assets),
            currentVersion: current,
            configuration: Self.configuration
        ))
    }

    func testRequiresTheCanonicalArchiveName() {
        let current = SemanticVersion("0.2.1")!
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.0", assetNames: ["renamed-artifact.zip"]),
            currentVersion: current,
            configuration: Self.configuration
        ), "a lone zip with another name might be the other app's archive")
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.3.0", assetNames: ["notes.txt"]),
            currentVersion: current,
            configuration: Self.configuration
        ))
    }

    func testPicksThisAppsArchiveFromASharedRelease() {
        let update = UpdateLogic.availableUpdate(
            from: release(tag: "v0.9.0", assetNames: [
                "monitorit-v0.9.0.zip", "monitorit-v0.9.0.zip.sha256",
                "sendit-v0.9.0.zip", "sendit-v0.9.0.zip.sha256",
            ]),
            currentVersion: SemanticVersion("0.1.0")!,
            configuration: Self.configuration
        )
        XCTAssertEqual(update?.zipAssetName, "sendit-v0.9.0.zip")
        XCTAssertEqual(update?.checksumAssetURL, URL(string: "https://example.com/sendit-v0.9.0.zip.sha256"))
    }

    func testIgnoresReleasesWithoutThisAppsArchiveOrWithOtherTags() {
        let current = SemanticVersion("0.1.0")!
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "v0.9.0", assetNames: ["monitorit-v0.9.0.zip"]),
            currentVersion: current,
            configuration: Self.configuration
        ))
        XCTAssertNil(UpdateLogic.availableUpdate(
            from: release(tag: "sendit-v0.9.0", assetNames: ["sendit-v0.9.0.zip"]),
            currentVersion: current,
            configuration: Self.configuration
        ), "the old per-app tags are no longer release tags")
    }

    func testPicksTheNewestRelease() {
        let releases = [
            release(tag: "v2.0.0", assetNames: ["monitorit-v2.0.0.zip"]),
            release(tag: "v0.4.0", assetNames: ["sendit-v0.4.0.zip"]),
            release(tag: "v0.5.0", prerelease: true, assetNames: ["sendit-v0.5.0.zip"]),
            release(tag: "v0.4.2", assetNames: ["sendit-v0.4.2.zip", "sendit-v0.4.2.zip.sha256"]),
            release(tag: "v0.3.9", assetNames: ["sendit-v0.3.9.zip"]),
        ]
        let update = UpdateLogic.newestUpdate(
            from: releases,
            currentVersion: SemanticVersion("0.4.0")!,
            configuration: Self.configuration
        )
        XCTAssertEqual(update?.version, SemanticVersion("0.4.2"))
        XCTAssertEqual(update?.tagName, "v0.4.2")
        XCTAssertNotNil(update?.checksumAssetURL)

        XCTAssertNil(UpdateLogic.newestUpdate(
            from: releases,
            currentVersion: SemanticVersion("0.4.2")!,
            configuration: Self.configuration
        ))
    }

    func testParsesOnlyReleaseTags() {
        XCTAssertEqual(UpdateConfiguration.version(fromTag: "v1.2.3"), SemanticVersion("1.2.3"))
        XCTAssertNil(UpdateConfiguration.version(fromTag: "1.2.3"))
        XCTAssertNil(UpdateConfiguration.version(fromTag: "sendit-v1.2.3"))
        XCTAssertNil(UpdateConfiguration.version(fromTag: "v1.2"))
    }

    func testChecksumAssetMustMatchChosenZipName() {
        let update = UpdateLogic.availableUpdate(
            from: release(
                tag: "v0.3.0",
                assetNames: ["sendit-v0.3.0.zip", "sendit-v0.2.1.zip.sha256"]
            ),
            currentVersion: SemanticVersion("0.2.1")!,
            configuration: Self.configuration
        )
        XCTAssertNil(update?.checksumAssetURL)
    }

    // MARK: Checksum file parsing

    private let digest = String(repeating: "ab", count: 32)

    func testParsesShasumOutputForNamedAsset() {
        let contents = "\(digest)  sendit-v0.3.0.zip\n"
        XCTAssertEqual(
            UpdateLogic.expectedChecksum(fromSha256File: contents, assetName: "sendit-v0.3.0.zip"),
            digest
        )
    }

    func testParsesBinaryModeAndBareDigestLines() {
        XCTAssertEqual(
            UpdateLogic.expectedChecksum(
                fromSha256File: "\(digest) *sendit-v0.3.0.zip",
                assetName: "sendit-v0.3.0.zip"
            ),
            digest
        )
        XCTAssertEqual(
            UpdateLogic.expectedChecksum(fromSha256File: digest, assetName: "anything.zip"),
            digest
        )
    }

    func testNormalizesDigestCaseAndRejectsWrongNameOrMalformedDigest() {
        XCTAssertEqual(
            UpdateLogic.expectedChecksum(
                fromSha256File: "\(digest.uppercased())  sendit-v0.3.0.zip",
                assetName: "sendit-v0.3.0.zip"
            ),
            digest
        )
        XCTAssertNil(UpdateLogic.expectedChecksum(
            fromSha256File: "\(digest)  other.zip",
            assetName: "sendit-v0.3.0.zip"
        ))
        XCTAssertNil(UpdateLogic.expectedChecksum(
            fromSha256File: "zzzz  sendit-v0.3.0.zip",
            assetName: "sendit-v0.3.0.zip"
        ))
        XCTAssertNil(UpdateLogic.expectedChecksum(fromSha256File: "", assetName: "a.zip"))
    }

    func testGitHubReleaseListPayloadDecodes() throws {
        // GET /repos/{owner}/{repo}/releases returns an array, newest first.
        let json = """
        [
          {
            "tag_name": "v0.3.0",
            "html_url": "https://github.com/habovh/ndi-sendit-monitorit/releases/tag/v0.3.0",
            "draft": false,
            "prerelease": false,
            "assets": [
              {
                "name": "sendit-v0.3.0.zip",
                "browser_download_url": "https://github.com/habovh/ndi-sendit-monitorit/releases/download/v0.3.0/sendit-v0.3.0.zip"
              }
            ]
          },
          {
            "tag_name": "v0.4.0",
            "html_url": "https://github.com/habovh/ndi-sendit-monitorit/releases/tag/untagged-0123456789abcdef",
            "draft": true,
            "prerelease": false,
            "assets": []
          }
        ]
        """
        let decoded = try JSONDecoder().decode([UpdateReleaseInfo].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].tagName, "v0.3.0")
        XCTAssertEqual(decoded[0].assets.first?.name, "sendit-v0.3.0.zip")
        XCTAssertTrue(decoded[1].draft)
    }
}
