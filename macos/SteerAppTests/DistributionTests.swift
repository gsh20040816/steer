// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import SteerApp
import SteerShared

final class DistributionTests: XCTestCase {
    func testCaskAvailabilityAndComparison() throws {
        let cask = """
        cask "steer" do
          version "0.16.10"
          sha256 "\(String(repeating: "a", count: 64))"
          url "https://github.com/fixture/steer/releases/download/v#{version}/steer-macos-arm64.zip"
          app "Steer.app"
        end
        """
        let remote = try SteerCask.version(Data(cask.utf8), repository: "fixture/steer")
        XCTAssertEqual(remote, "0.16.10")
        XCTAssertTrue(SteerCask.newer(remote, than: "0.16.9"))
        XCTAssertFalse(SteerCask.newer(remote, than: remote))
        XCTAssertFalse(SteerCask.newer(remote, than: "0.17.0"))
        for field in ["sha256", "app \"Steer.app\"", "fixture/steer", "0.16.10"] {
            XCTAssertThrowsError(try SteerCask.version(Data(cask.replacingOccurrences(of: field, with: "x").utf8), repository: "fixture/steer"))
        }
        XCTAssertThrowsError(try SteerCask.version(Data("{\"tag_name\":\"v0.18.0\"}".utf8)))
    }

    func testPrereleaseBuildsUseAlphaCask() {
        XCTAssertEqual(SteerCask.prerelease("0.16.0-alpha.2"), "0.16.0-alpha.2")
        XCTAssertNil(SteerCask.prerelease("0.16.0"))
        XCTAssertNil(SteerCask.prerelease(""))
        XCTAssertEqual(SteerCask.alphaCommand(tap: "Example/homebrew-tools"),
                       "brew update && brew upgrade --cask example/tools/steer@alpha")
    }

    func testSystemExtensionUpgrade() {
        XCTAssertTrue(TunnelActivation.allowsReplacement(current: "9", incoming: "12"))
        XCTAssertFalse(TunnelActivation.allowsReplacement(current: "120", incoming: "12"))
        XCTAssertTrue(TunnelActivation.allowsReplacement(current: "12", incoming: "12"))
        XCTAssertEqual(SteerConstants.systemExtensionPath, "Contents/Library/SystemExtensions/\(SteerConstants.tunnelBundleIdentifier).systemextension")
    }

    func testSnapshotRestrictsProviderAndSubscriptionWrites() {
        for name in ["../etc", "/etc/file", "state/subscriptions/../bad.json", "state/subscriptions/../../a.json",
                     "state/subscription-nodes/evil.json\0", "run/current.json", "geodata-seed/rules/../../steer-geo.srs",
                     "other/config.json", "state/subscriptions/.hidden.json", "state/subscriptions/sub/file.json"] {
            XCTAssertFalse(TunnelSnapshot.allowed(name, runtime: true), name)
        }
        XCTAssertTrue(TunnelSnapshot.allowed("state/subscription-nodes/a.json", runtime: false))
        XCTAssertTrue(TunnelSnapshot.allowed("geodata-seed/rules/steer-geoip-cn.srs", runtime: true))
        XCTAssertFalse(TunnelSnapshot.allowed("geodata-seed/rules/steer-geoip-cn.srs", runtime: false))
        XCTAssertFalse(TunnelSnapshot.allowed(TunnelSnapshot.selection, runtime: false))
    }

    func testSnapshotMirrorsAcrossContainersAndDetectsConcurrentEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = NEStoragePaths.resolve(overrideRoot: root.appendingPathComponent("user"))
        let ext = NEStoragePaths.resolve(overrideRoot: root.appendingPathComponent("private"))
        try app.prepareContainerAndSeedGeoData()
        let url = URL(fileURLWithPath: app.configPath)
        try Data("saved".utf8).write(to: url)
        let original = try TunnelSnapshot.read(app, runtime: false)
        try original.write(ext, runtime: false)
        XCTAssertEqual(try TunnelSnapshot.read(ext, runtime: false), original)
        var updated = original
        updated.files["state/subscription-nodes/a.json"] = Data("[]".utf8)
        try TunnelClient.merge(app, expected: original, next: updated)
        XCTAssertEqual(try TunnelSnapshot.read(app, runtime: false), updated)
        try Data("edited".utf8).write(to: url)
        XCTAssertThrowsError(try TunnelClient.merge(app, expected: updated, next: original))
        XCTAssertEqual(try String(contentsOf: url), "edited")
    }
}
