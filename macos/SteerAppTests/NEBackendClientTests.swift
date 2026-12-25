// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
@testable import SteerApp
import SteerShared

final class NEBackendClientTests: XCTestCase {
    func testLoopbackStaysOnLo0WhenApplyingSavedIPv4Routes() throws {
        let routes = #"""
        [
          {"destination_address":"127.0.0.0","subnet_mask":"255.0.0.0"},
          {"destination_address":"127.0.0.1","subnet_mask":"255.255.255.255"},
          {"destination_address":"0.0.0.0","subnet_mask":"0.0.0.0"},
          {"destination_address":"0.0.0.0","subnet_mask":"255.0.0.0"},
          {"destination_address":"10.8.0.0","subnet_mask":"255.255.255.0"},
          {"destination_address":"192.168.174.220","subnet_mask":"255.255.255.255"}
        ]
        """#
        let decoded = try JSONDecoder().decode([NERouteIPv4Payload].self, from: Data(routes.utf8))
        XCTAssertEqual(decoded.filter { !$0.isLoopback }.map(\.destinationAddress),
                       ["0.0.0.0", "0.0.0.0", "10.8.0.0", "192.168.174.220"])
        XCTAssertEqual(decoded.filter { !$0.isLoopback && !$0.isUnspecified }.map(\.destinationAddress),
                       ["10.8.0.0", "192.168.174.220"])
        XCTAssertEqual(decoded.filter(\.isDefault).count, 1)
    }

    func testIPv6RouteBoundaryFiltersLoopbackAndUnspecifiedExclusions() throws {
        let routes = #"""
        [
          {"destination_address":"::","network_prefix_length":0},
          {"destination_address":"::","network_prefix_length":127},
          {"destination_address":"::","network_prefix_length":128},
          {"destination_address":"::1","network_prefix_length":128},
          {"destination_address":"::ffff:0:0","network_prefix_length":96},
          {"destination_address":"fe80::","network_prefix_length":10}
        ]
        """#
        let decoded = try JSONDecoder().decode([NERouteIPv6Payload].self, from: Data(routes.utf8))
        XCTAssertEqual(decoded.filter(\.isDefault).map(\.networkPrefixLength), [0])
        XCTAssertEqual(decoded.filter { !$0.isLoopback && !$0.isUnspecified }.map(\.destinationAddress),
                       ["::ffff:0:0", "fe80::"])
    }

    func testNEBackendClientConfigurationLifecycleAndEmbeddedSingBox() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("steer-ne-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = NEStoragePaths.resolve(overrideRoot: tempRoot)
        let client = NEBackendClient(paths: paths)

        // 1. Initial load seeds default schema-10 config.
        let initial = try await client.loadConfiguration()
        XCTAssertFalse(initial.revision.isEmpty)
        XCTAssertTrue(initial.document.contains("\"schema_version\": 10"))

        // 2. Validate against embedded Go + sing-box rules.
        let validation = try await client.validate(document: initial.document)
        XCTAssertTrue(validation.ok, "expected initial seeded config to validate: \(validation.errors)")

        // 3. Save with revision check & verify conflict handling.
        let saveOutcome = try await client.save(document: initial.document, expectedRevision: initial.revision)
        XCTAssertTrue(saveOutcome.validation.ok)

        do {
            _ = try await client.save(document: initial.document, expectedRevision: "sha256-outdated")
            XCTFail("expected revision conflict")
        } catch BackendClientError.revisionConflict(let currentRevision) {
            XCTAssertEqual(currentRevision, saveOutcome.revision)
        }

        // 4. Disabling via prepare-set-enabled decodes cleanly when network_settings is omitted.
        var disableReq = NEOperationRequest(operation: "prepare-set-enabled", paths: paths)
        disableReq.enabled = false
        let rawDisable = try SteerNECoreBridge.invokeData(disableReq)
        struct TestEnvelope: Decodable {
            let ok: Bool
            let prepare: NEPreparePayload?
        }
        let decodedDisable = try JSONDecoder().decode(TestEnvelope.self, from: rawDisable)
        XCTAssertTrue(decodedDisable.ok)
        XCTAssertEqual(decodedDisable.prepare?.enabled, false)
        XCTAssertNil(decodedDisable.prepare?.networkSettings)

        // 5. Embedded versions (including with_naive_outbound) and node import work in-process.
        let versions = try await client.versions()
        XCTAssertEqual(versions.helper, "0.16.0-alpha.10")
        XCTAssertTrue(versions.singBox.contains("1.14.4"))
        XCTAssertTrue(versions.singBoxTags.contains("with_wireguard"))
        XCTAssertTrue(versions.singBoxTags.contains("with_naive_outbound"))

        let imported = try await client.parseNodes(document: "socks://192.0.2.25:1080#TestSocks\n")
        XCTAssertEqual(imported.nodes.count, 1)

        // 6. Fresh first-launch componentStatus reports installed=true so AppModel loads config immediately without empty-draft errors.
        let freshComponents = await client.componentStatus()
        XCTAssertTrue(freshComponents.installed)
    }

    func testNEBackendClientImportsLegacyLaunchDaemonConfigSafely() async throws {
        let fm = FileManager.default
        let legacyRoot = fm.temporaryDirectory
            .appendingPathComponent("steer-legacy-test-\(UUID().uuidString)", isDirectory: true)
        let neRoot = fm.temporaryDirectory
            .appendingPathComponent("steer-ne-import-test-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: legacyRoot)
            try? fm.removeItem(at: neRoot)
        }

        let legacyConfigDir = legacyRoot.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: legacyConfigDir, withIntermediateDirectories: true)
        let seedPaths = NEStoragePaths.resolve(overrideRoot: legacyRoot)
        let seedClient = NEBackendClient(paths: seedPaths)
        let seeded = try await seedClient.loadConfiguration()
        let enabledLegacy = seeded.document
            .replacingOccurrences(of: "\"enabled\": false", with: "\"enabled\": true")
            .replacingOccurrences(of: "\"log_level\": \"warn\"", with: "\"log_level\": \"info\"")
        try Data(enabledLegacy.utf8).write(to: legacyConfigDir.appendingPathComponent("config.json"))
        try Data("1".utf8).write(to: legacyRoot.appendingPathComponent("launchd-installed"))

        let migratedPaths = NEStoragePaths.resolve(overrideRoot: neRoot, legacySupportDirectory: legacyRoot.path)
        let migratedClient = NEBackendClient(paths: migratedPaths)
        let migrated = try await migratedClient.loadConfiguration()
        XCTAssertTrue(migrated.document.contains("\"log_level\": \"info\""))
        XCTAssertTrue(migrated.document.contains("\"enabled\": false"))

        let comp = await migratedClient.componentStatus()
        XCTAssertTrue(comp.hasInstalledArtifacts)
        XCTAssertTrue(comp.facts.contains { $0.id == "legacy_launchdaemon" && $0.state == .outdated })
    }
}
