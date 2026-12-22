// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
import SteerShared
@testable import SteerApp

final class SubscriptionStatusTests: XCTestCase {
    func testLocalSourceSyncThroughEmbeddedCore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = NEBackendClient(paths: .resolve(overrideRoot: dir))
        let snapshot = try await backend.loadConfiguration()
        let file = dir.appendingPathComponent("来源.yaml")
        let yaml = "proxies: [{name: test, type: socks5, server: node.example, port: 1080}]"
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        let token = try LocalSourceFile.register(file)
        defer { UserDefaults.standard.removeObject(forKey: token) }
        XCTAssertTrue(LocalSourceFile.isLocal(token))
        XCTAssertEqual(LocalSourceFile.name(token), file.lastPathComponent)
        XCTAssertFalse(token.contains(dir.path))
        XCTAssertFalse(LocalSourceFile.isLocal(file.absoluteString))
        XCTAssertThrowsError(try LocalSourceFile.read(file.absoluteString))

        var config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.document.utf8)) as? [String: Any])
        config["subscriptions"] = [["id": "local", "enabled": true, "url": token],
                                   ["id": "remote", "enabled": true, "url": "https://example.invalid"]]
        let document = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        _ = try await backend.save(document: document, expectedRevision: snapshot.revision)

        let remote = try await backend.sourceRefreshRequest(id: "remote")
        XCTAssertEqual(remote.operation, "subscription-update")
        XCTAssertNil(remote.document)
        let due = try await backend.sourceRefreshRequest(id: nil)
        XCTAssertNil(due.document)
        func sync(_ override: String? = nil) async throws -> Bool {
            var request = try await backend.sourceRefreshRequest(id: "local")
            XCTAssertEqual(request.operation, "subscription-file")
            XCTAssertEqual(request.target, token)
            if let override { request.target = override }
            let response = try await SteerNECoreBridge.invokeAsync(request)
            return (try JSONSerialization.jsonObject(with: response) as? [String: Any])?["ok"] as? Bool == true
        }
        let first = try await sync()
        XCTAssertTrue(first)
        let inventory = try await backend.subscriptionNodes()
        XCTAssertEqual(inventory.subscriptions.first?.nodes.first?.object["name"]?.stringValue, "test")
        try yaml.replacingOccurrences(of: "test", with: "changed").write(to: file, atomically: true, encoding: .utf8)
        let second = try await sync()
        XCTAssertTrue(second)
        let updated = try await backend.subscriptionNodes()
        XCTAssertEqual(updated.subscriptions.first?.nodes.first?.object["name"]?.stringValue, "changed")
        let wrong = try await sync("steer-local:" + String(repeating: "0", count: 32))
        XCTAssertFalse(wrong)
        try "proxies: []".write(to: file, atomically: true, encoding: .utf8)
        let invalid = try await sync()
        XCTAssertFalse(invalid)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try LocalSourceFile.read(token))
        let remaining = try await backend.subscriptionNodes()
        XCTAssertEqual(remaining, updated)
        let final = try await backend.loadConfiguration()
        XCTAssertFalse(final.document.contains("node.example"))
        XCTAssertFalse(final.document.contains(dir.path))
    }

    func testRejectNonTextAndOversizedFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([0xff, 0]).write(to: file)
        let token = try LocalSourceFile.register(file)
        defer { UserDefaults.standard.removeObject(forKey: token) }
        XCTAssertThrowsError(try LocalSourceFile.read(token))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(LocalSourceFile.limit + 1))
        try handle.close()
        XCTAssertThrowsError(try LocalSourceFile.read(token)) {
            XCTAssertEqual($0 as? LocalSourceFile.Failure, .oversized)
        }
    }

    private struct FixtureDocument: Decodable {
        let schemaVersion: Int
        let subscriptionNodes: SubscriptionNodeInventory
        let cases: [FixtureCase]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case subscriptionNodes = "subscription_nodes"
            case cases
        }
    }

    private struct FixtureCase: Decodable {
        let name: String
        let status: SubscriptionRuntimeStatus
    }

    private func fixtures() throws -> FixtureDocument {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repositoryRoot.appendingPathComponent("ui/subscription-status-fixtures.json")
        let decoder = JSONDecoder()
        return try decoder.decode(FixtureDocument.self, from: Data(contentsOf: url))
    }

    func testSharedSubscriptionStatusFixtureCoversEveryLifecycleState() throws {
        let document = try fixtures()
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(Set(document.cases.map(\.name)), Set([
            "never-fetched", "success", "success-with-skipped",
            "failed-after-success-with-referenced-stale", "disabled",
        ]))

        let byName = Dictionary(uniqueKeysWithValues: document.cases.map { ($0.name, $0.status) })
        XCTAssertEqual(byName["never-fetched"]?.stateLabel, "未抓取")
        XCTAssertEqual(byName["success"]?.stateLabel, "成功")
        XCTAssertEqual(byName["success-with-skipped"]?.stateLabel, "成功 · 跳过 2")
        XCTAssertEqual(byName["disabled"]?.stateLabel, "已停用")

        let failed = try XCTUnwrap(byName["failed-after-success-with-referenced-stale"])
        XCTAssertEqual(failed.stateLabel, "最近失败")
        XCTAssertEqual(failed.lastSuccess, "2026-08-26T02:00:00Z")
        XCTAssertEqual(failed.lastFailure?.summary, "subscription server returned HTTP 503")
        XCTAssertEqual(failed.inventorySummary, "新增 0 · 当前 1 · 已失效 1 · 已跳过 1")
        XCTAssertEqual(failed.stale[0].referencedBy.first?.id, "proxy")

        // The stored nodes of the same subscriptions, as the read interface lists them.
        XCTAssertEqual(document.subscriptionNodes.subscriptions.map(\.id), document.cases.map(\.status.id))
        for status in document.cases.map(\.status) {
            let nodes = document.subscriptionNodes.subscriptions.first { $0.id == status.id }?.nodes ?? []
            XCTAssertEqual(nodes.count, status.nodeCount, status.id)
            XCTAssertEqual(nodes.filter(\.pinnedStale).map(\.id), status.stale.map(\.id), status.id)
            XCTAssertTrue(nodes.allSatisfy { $0.manualCopy?["id"] == nil && $0.manualCopy?["source_subscription"] == nil })
        }
    }
}

extension SubscriptionStatusTests {
    func testFractionalStatusDatesAcrossRetry() throws {
        func status(_ success: String, _ failure: String) throws -> SubscriptionRuntimeStatus {
            let input = #"{"id":"test","enabled":true,"url":"https://example.org","never_fetched":false,"last_success":"\#(success)","last_failure":{"at":"\#(failure)","summary":"subscription request timed out"}}"#
            return try JSONDecoder().decode(SubscriptionRuntimeStatus.self, from: Data(input.utf8))
        }
        let recovered = try status("2026-12-17T04:38:57.91017Z", "2026-12-17T04:38:57.606736Z")
        XCTAssertFalse(recovered.lastFailureIsLatest)
        XCTAssertEqual(recovered.stateLabel, "成功")
        XCTAssertNotNil(recovered.lastSuccessLabel)
        XCTAssertNil(recovered.failureHint)
        let failed = try status("2026-12-17T12:38:57.123456780+08:00", "2026-12-17T04:38:57.123456789Z")
        XCTAssertTrue(failed.lastFailureIsLatest)
        XCTAssertTrue(failed.failureHint?.contains("超时") == true)
        XCTAssertFalse(try status("2026-12-17T04:38:58Z", "2026-12-17T04:38:57.99Z").lastFailureIsLatest)
    }
}
