// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
import SteerShared
@testable import SteerApp

final class ConfigurationInspectorTests: XCTestCase {
    func testConfirmedStopIsNotAFailureEvenWhenSavedConfigurationIsEnabled() throws {
        var state = OverviewLifecycleState()
        state.saved.available = true
        state.active = try JSONDecoder().decode(RuntimeStatus.self, from: Data(#"""
        {"generation_id":"previous","runtime_digest":"old","error":"Network Extension 隧道未连接",
         "last_apply":{"sequence":"1","result":{"ok":false,"error":"previous timeout"}}}
        """#.utf8))
        state.pendingApply = true
        let off = NEBackendClient.reconcileOverview(state, confirmedDisconnected: true)
        XCTAssertTrue(off.active.generationID.isEmpty)
        XCTAssertTrue(off.active.error.isEmpty)
        XCTAssertFalse(off.active.healthy)
        XCTAssertFalse(off.pendingApply)
        XCTAssertEqual(off.active.lastApply?.result.error, "previous timeout")
        XCTAssertEqual(NEBackendClient.reconcileOverview(state, confirmedDisconnected: false), state)
        state.saved.enabled = true
        let stopped = NEBackendClient.reconcileOverview(state, confirmedDisconnected: true)
        XCTAssertTrue(stopped.active.error.isEmpty)
        XCTAssertTrue(stopped.active.generationID.isEmpty)
        XCTAssertFalse(stopped.pendingApply)
        XCTAssertEqual(stopped.active.lastApply, state.active.lastApply)
        state.saved.enabled = false
        state.active.error = "read failed"
        XCTAssertEqual(NEBackendClient.reconcileOverview(state, confirmedDisconnected: true), state)
        state.active.healthy = true
        state.active.error = ""
        XCTAssertEqual(NEBackendClient.reconcileOverview(state, confirmedDisconnected: true), state)
    }

    func testTagLookupFindsBothSources() {
        let group = ConfigurationOrigin(section: "出口", label: "Proxy", reference: "steer-route-main", owner: "A", enabled: true)
        let node = ConfigurationOrigin(section: "节点", label: "Node", reference: "jp-1", owner: "B", enabled: true)
        for tag in ["steer-route-main-node-jp-1", "steer-route-main-udp-node-jp-1"] {
            XCTAssertTrue(group.matches(tag))
            XCTAssertTrue(node.matches(tag))
        }
        XCTAssertFalse(group.matches("steer-route-mainland-node-jp-1"))
        XCTAssertTrue(group.matches("steer-dns-office-via-main"))
    }

    func testEmbeddedPreviewHasMacDefaultsAndDoesNotSave() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let paths = NEStoragePaths.resolve(overrideRoot: temp)
        let client = NEBackendClient(paths: paths)
        let saved = try await client.loadConfiguration()
        let preview = try await client.inspectConfiguration(document: saved.document, loaded: false)
        XCTAssertFalse(preview.loaded)
        let all = try await preview.formatted(section: "")
        XCTAssertTrue(all.contains("steer-tun"))
        XCTAssertTrue(all.contains("steer-dns-local-dhcp"))
        let dns = try await preview.formatted(section: "dns")
        let part = try JSONDecoder().decode([String:JSONValue].self, from: Data(dns.utf8))
        XCTAssertEqual(Array(part.keys), ["dns"])
        do {
            _ = try await client.inspectConfiguration(document: "{", loaded: false)
            XCTFail("Malformed working copy was accepted")
        } catch { }
        let after = try await client.loadConfiguration()
        XCTAssertEqual(after.revision, saved.revision)
        XCTAssertEqual(after.document, saved.document)
    }

    func testDraftComparisonReportsFieldsWithoutValues() async throws {
        let before = #"{"main":{"enabled":false},"nodes":[{"id":"a","password":"oldsecret"},{"id":"b"},{"id":"c"}]}"#
        let after = #"{"main":{"enabled":true},"nodes":[{"id":"b"},{"id":"a","password":"newsecret"},{"id":"d"}]}"#
        let diff = try await DraftEdits.compare(saved: before, current: after)
        XCTAssertEqual(diff.map(\.action), ["modified","modified","added","removed","reordered"])
        XCTAssertEqual(diff[0].fields, ["enabled"])
        XCTAssertEqual(diff[1].fields, ["password"])
        XCTAssertEqual(diff[1].idValue, "a")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(diff), as: UTF8.self).contains("secret"))
        let unchanged = try await DraftEdits.compare(saved: before, current: "  " + before)
        XCTAssertTrue(unchanged.isEmpty)
    }

    @MainActor
    func testSourceIsSeparateFromNextSyncAndNeverShowsFeedURL() async throws {
        let model = AppModel()
        model.rawJSON = #"""
        {"subscriptions":[{"id":"one","name":"First","url":"https://example.test/SECRET","mode":"policy","auto_apply_rules":false,
          "dns_hosts":{"school.example":["10.1.1.1"]}},{"id":"two","name":"Second","auto_apply_nodes":false,"auto_apply_rules":true}],
         "rules":[{"id":"x","name":"School","source_subscription":"one"}],
         "routes":[{"id":"d","kind":"direct"},{"id":"w","kind":"wireguard","source_subscription":"one"}],
         "wireguard_tunnels":[{"id":"t","source_subscription":"one","private_key":"SECRET"}],
         "local_proxies":[{"id":"p","password":"SECRET"}]}
        """#
        let initial = model.rawJSON
        let rows = ConfigurationOrigin.rows(model)
        XCTAssertEqual(model.importedRuleSource, "one")
        XCTAssertEqual(model.selectedRuleSource, "two")
        XCTAssertEqual(model.draftItems(for: "subscriptions").map(model.subscriptionScope),
                       [.init(nodes:true, rules:false), .init(nodes:false, rules:true)])
        XCTAssertEqual(rows.first { $0.reference == "steer-wg-t" }?.owner, "First")
        XCTAssertEqual(rows.first { $0.reference == "steer-route-w" }?.owner, "First")
        XCTAssertEqual(rows.first { $0.reference == "steer-local-p" }?.owner, "本地配置")
        XCTAssertEqual(rows.first { $0.label == "school.example" }?.owner, "First")
        XCTAssertEqual(rows.first { $0.reference == "steer-tun" }?.owner, "Steer 自动生成")
        XCTAssertFalse(String(describing: rows).contains("SECRET"))
        model.navigateToDestination("configuration")
        XCTAssertEqual(model.selectedPage, .core)
        XCTAssertEqual(model.navigation.coreSubTab, .raw)
        do {
            _ = try await model.inspectConfiguration(loaded: true)
            XCTFail("Disconnected inspector must not show a compiled preview as live")
        } catch { }
        XCTAssertEqual(model.rawJSON, initial)
        XCTAssertFalse(model.isDirty)
    }
}
