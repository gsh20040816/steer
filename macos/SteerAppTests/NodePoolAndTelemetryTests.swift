// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SteerApp

private actor FakeTelemetryActor {
    var snapshots: [TelemetrySnapshot] = []
    var lastSnapshot = TelemetrySnapshot(available: false)
    var fetchCount = 0
    var closeCalls: [String?] = []
    var selectCalls: [(group: String, target: String)] = []

    func enqueue(_ snapshot: TelemetrySnapshot) {
        snapshots.append(snapshot)
    }

    func fetch() -> TelemetrySnapshot {
        fetchCount += 1
        if !snapshots.isEmpty {
            lastSnapshot = snapshots.removeFirst()
        }
        return lastSnapshot
    }

    func recordClose(_ id: String?) {
        closeCalls.append(id)
    }

    func recordSelect(group: String, target: String) {
        selectCalls.append((group: group, target: target))
    }
}

@MainActor
final class NodePoolAndTelemetryTests: XCTestCase {
    func testTelemetrySnapshotDecodesControlCLIJSONAndUpdatesMonitor() async throws {
        let json = #"""
        {
          "available": true,
          "clash_addr": "127.0.0.1:9099",
          "download_total": 10240,
          "upload_total": 2048,
          "connections": [
            {
              "id": "conn-1",
              "host": "example.com",
              "destination_ip": "93.184.216.34",
              "destination_port": "443",
              "source_ip": "198.18.0.1",
              "network": "tcp",
              "rule": "final",
              "rule_payload": "",
              "chains": ["steer-route-r1", "steer-route-r1-auto", "steer-route-r1-node-n1"],
              "upload": 512,
              "download": 4096,
              "start": "2026-12-01T12:00:00Z"
            }
          ],
          "proxies": {
            "steer-route-r1": {
              "name": "steer-route-r1",
              "type": "Selector",
              "now": "steer-route-r1-auto",
              "all": ["steer-route-r1-node-n1", "steer-route-r1-node-n2", "steer-route-r1-auto"],
              "delay_ms": 0
            },
            "steer-route-r1-udp": {
              "name": "steer-route-r1-udp",
              "type": "Selector",
              "now": "steer-route-r1-udp-node-n2",
              "all": ["steer-route-r1-udp-node-n1", "steer-route-r1-udp-node-n2", "steer-route-r1-udp-auto"]
            }
          }
        }
        """#
        let decoded = try JSONDecoder().decode(TelemetrySnapshot.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.available)
        XCTAssertEqual(decoded.downloadTotal, 10_240)
        XCTAssertEqual(decoded.uploadTotal, 2_048)
        XCTAssertEqual(decoded.connections.count, 1)
        XCTAssertEqual(decoded.connections[0].destinationIP, "93.184.216.34")
        XCTAssertEqual(decoded.proxies["steer-route-r1"]?.now, "steer-route-r1-auto")
        XCTAssertEqual(decoded.proxies["steer-route-r1-udp"]?.delayMS, 0)

        let actor = FakeTelemetryActor()
        await actor.enqueue(decoded)
        let refreshed = TelemetrySnapshot(
            available: true,
            downloadTotal: 20_480,
            uploadTotal: 4_096,
            connections: decoded.connections,
            proxies: [
                "steer-route-r1": TelemetryProxyInfo(
                    name: "steer-route-r1",
                    type: "Selector",
                    now: "steer-route-r1-node-n2",
                    all: ["steer-route-r1-node-n1", "steer-route-r1-node-n2", "steer-route-r1-auto"],
                    delayMS: 0
                ),
            ]
        )
        await actor.enqueue(refreshed)

        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { await actor.fetch() },
            closeConnection: { await actor.recordClose($0) },
            selectProxy: { await actor.recordSelect(group: $0, target: $1) }
        ))

        monitor.poll()
        try await waitUntil { monitor.available && monitor.downloadTotal == 10_240 }
        XCTAssertEqual(monitor.connections.first?.network, "TCP")
        XCTAssertEqual(monitor.proxies["steer-route-r1"]?.all.count, 3)

        monitor.selectProxy(group: "steer-route-r1", target: "steer-route-r1-node-n2")
        try await waitUntil {
            await actor.fetchCount >= 2 && monitor.proxies["steer-route-r1"]?.now == "steer-route-r1-node-n2"
        }
        let selectCalls = await actor.selectCalls
        XCTAssertEqual(selectCalls.count, 1)
        XCTAssertEqual(selectCalls[0].group, "steer-route-r1")
        XCTAssertEqual(selectCalls[0].target, "steer-route-r1-node-n2")

        monitor.closeConnection(id: "conn-1")
        try await waitUntil { await actor.closeCalls.count == 1 }
        let closeCalls = await actor.closeCalls
        XCTAssertEqual(closeCalls.first ?? nil, "conn-1")

        // When telemetry snapshot says available == false, state and proxies reset.
        await actor.enqueue(TelemetrySnapshot(available: false))
        monitor.poll()
        try await waitUntil { !monitor.available }
        XCTAssertTrue(monitor.proxies.isEmpty)
        XCTAssertTrue(monitor.connections.isEmpty)
    }

    func testCompilerTagFormattingForPrimaryUDPAndAutoSelectors() {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "main": {"schema_version": 10},
          "nodes": [
            {"id": "node-1", "enabled": true, "name": "lax-01 Reality", "type": "vless", "server": "1.example", "server_port": 443},
            {"id": "node-2", "enabled": true, "name": "lax-01 Hysteria2", "type": "hysteria2", "server": "2.example", "server_port": 443}
          ],
          "routes": [
            {"id": "direct", "enabled": true, "kind": "direct"},
            {"id": "route-us", "enabled": true, "name": "美国专线", "kind": "single", "nodes": ["node-1", "node-2"], "udp_node": "node-2"},
            {"id": "route-udp", "enabled": true, "name": "专用路线", "kind": "single", "node": "node-1"}
          ]
        }
        """#

        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-us-auto"), "自动选优")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-us-udp-auto"), "自动选优 (UDP)")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-us-node-node-1"), "美国专线 / lax-01 Reality")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-us-udp-node-node-2"), "美国专线 / lax-01 Hysteria2 (UDP)")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-us-udp"), "美国专线 (UDP)")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-udp-node-node-1"), "专用路线 / lax-01 Reality")

        XCTAssertEqual(model.displayMemberName(forSelectorMemberTag: "steer-route-route-us-auto"), "自动选优")
        XCTAssertEqual(model.displayMemberName(forSelectorMemberTag: "steer-route-route-us-udp-auto"), "自动选优")
        XCTAssertEqual(model.displayMemberName(forSelectorMemberTag: "steer-route-route-us-node-node-1"), "lax-01 Reality")
        XCTAssertEqual(model.displayMemberName(forSelectorMemberTag: "steer-route-route-us-udp-node-node-2"), "lax-01 Hysteria2")
    }

    func testRouteNodePoolNormalizationOrderAndAutoUDPProtocols() {
        for proto in ["hysteria2", "hysteria", "tuic", "shadowsocks"] {
            XCTAssertTrue(RouteNodePool.shouldAutoEnableUDP(protocolType: proto), proto)
        }
        for proto in ["vless", "vmess", "trojan", "socks", "http", "ssh"] {
            XCTAssertFalse(RouteNodePool.shouldAutoEnableUDP(protocolType: proto), proto)
        }

        // 1 primary, 0 UDP -> "node" only, no "nodes", no "udp_node", no "udp_nodes"
        var route: [String: JSONValue] = ["id": .string("r1"), "enabled": .bool(true), "kind": .string("single")]
        RouteNodePool.normalize(&route, primaryIDs: ["n1"], udpSelection: [])
        XCTAssertEqual(route["node"]?.stringValue, "n1")
        XCTAssertNil(route["nodes"])
        XCTAssertNil(route["udp_node"])
        XCTAssertNil(route["udp_nodes"])

        // 3 primary, 2 UDP (specified in reverse set order) -> "nodes", "udp_nodes" matches primary order
        RouteNodePool.normalize(&route, primaryIDs: ["n3", "n1", "n2"], udpSelection: ["n2", "n3"])
        XCTAssertNil(route["node"])
        XCTAssertEqual(route["nodes"]?.arrayValue?.compactMap(\.stringValue), ["n3", "n1", "n2"])
        XCTAssertNil(route["udp_node"])
        XCTAssertEqual(route["udp_nodes"]?.arrayValue?.compactMap(\.stringValue), ["n3", "n2"])

        // 2 primary, 1 UDP -> "nodes", "udp_node" only
        RouteNodePool.normalize(&route, primaryIDs: ["n1", "n2"], udpSelection: ["n2"])
        XCTAssertNil(route["node"])
        XCTAssertEqual(route["nodes"]?.arrayValue?.compactMap(\.stringValue), ["n1", "n2"])
        XCTAssertEqual(route["udp_node"]?.stringValue, "n2")
        XCTAssertNil(route["udp_nodes"])

        // Ambiguous stored input normalized cleanly without AMBIGUOUS_ROUTE_NODES / AMBIGUOUS_ROUTE_UDP_NODES
        let ambiguous: [String: JSONValue] = [
            "id": .string("r2"),
            "kind": .string("single"),
            "node": .string("n1"),
            "nodes": .array([.string("n1"), .string("n2"), .string("n1")]),
            "udp_node": .string("n2"),
            "udp_nodes": .array([.string("n2")]),
        ]
        let cleaned = normalizedObject(ambiguous, key: "routes")
        XCTAssertNil(cleaned["node"])
        XCTAssertEqual(cleaned["nodes"]?.arrayValue?.compactMap(\.stringValue), ["n1", "n2"])
        XCTAssertEqual(cleaned["udp_node"]?.stringValue, "n2")
        XCTAssertNil(cleaned["udp_nodes"])

        // Legacy route with external udp_node (B not in primary [A]) survives normalization
        let legacy: [String: JSONValue] = [
            "id": .string("r-legacy"),
            "kind": .string("single"),
            "node": .string("n-a"),
            "udp_node": .string("n-b"),
        ]
        let cleanedLegacy = normalizedObject(legacy, key: "routes")
        XCTAssertEqual(cleanedLegacy["node"]?.stringValue, "n-a")
        XCTAssertEqual(cleanedLegacy["udp_node"]?.stringValue, "n-b")
        XCTAssertNil(cleanedLegacy["nodes"])
        XCTAssertNil(cleanedLegacy["udp_nodes"])
    }

    func testMultiNodeRouteDetailReferencesAndValidationMessages() {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "main": {"schema_version": 10},
          "nodes": [
            {"id": "n1", "enabled": true, "name": "lax-01 Reality", "type": "vless", "server": "1.example", "server_port": 443},
            {"id": "n2", "enabled": true, "name": "lax-01 Hysteria2", "type": "hysteria2", "server": "2.example", "server_port": 443},
            {"id": "n3", "enabled": true, "name": "lax-02 TUIC", "type": "tuic", "server": "3.example", "server_port": 443}
          ],
          "routes": [
            {"id": "direct", "enabled": true, "kind": "direct"},
            {"id": "r-pool", "enabled": true, "name": "美西池", "kind": "single", "nodes": ["n1", "n2", "n3"], "udp_nodes": ["n2", "n3"]},
            {"id": "r-chain", "enabled": true, "name": "中转链", "kind": "single", "node": "n1", "detour": "r-pool"}
          ]
        }
        """#

        let poolItem = model.draftItems(for: "routes").first { $0.identifier == "r-pool" }
        XCTAssertEqual(poolItem?.detail, "lax-01 Reality +2 · UDP lax-01 Hysteria2 +1")

        // Reference guard detects membership in nodes and udp_nodes
        XCTAssertEqual(model.nodeReferences("n3").map(\.sourceID), ["r-pool"])
        XCTAssertNotNil(model.deletionBlockReason(for: "nodes", at: 2))

        // Valid multi-node detour chain passes routeDetourProblem
        XCTAssertNil(model.routeDetourProblem(routeID: "r-chain", detourID: "r-pool"))

        // New UDP route validation codes localize cleanly
        for code in ["AMBIGUOUS_ROUTE_UDP_NODES", "DUPLICATE_ROUTE_UDP_NODE", "ROUTE_UDP_NODE_NOT_IN_PRIMARY"] {
            let msg = DiagnosticsView.validationIssueMessage(
                ValidationIssue(code: code, objectType: "route", objectID: "r-pool", option: "udp_nodes", message: "raw \(code)")
            )
            XCTAssertFalse(msg.contains("r-pool"))
            XCTAssertFalse(msg.contains("raw "))
            XCTAssertNotEqual(msg, "配置项校验未通过")
        }
    }

    @MainActor
    func testIntentDiffSummaryAndTelemetryRouteDelayTesting() async throws {
        let diff = IntentDiffPayload(
            hasActive: true,
            hasChanges: true,
            willRestart: true,
            hotSwitchOnly: false,
            changes: [
                IntentDiffChange(section: "routes", action: "modified", idValue: "proxy", name: "Proxy", fields: ["nodes"]),
                IntentDiffChange(section: "rules", action: "reordered"),
            ]
        )
        XCTAssertEqual(diff.conciseSummary, "将重启核心：路由 1 项、分流规则 1 项")
        XCTAssertEqual(diff.changes[0].fieldsSummary, "候选节点")
        XCTAssertEqual(diff.changes[1].actionLabel, "重排顺序")

        final class DelayCallRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var groups: [String] = []
            var targets: [String] = []
            func record(group: String?, target: String?) {
                lock.lock()
                defer { lock.unlock() }
                if let group { groups.append(group) }
                if let target { targets.append(target) }
            }
        }
        let recorder = DelayCallRecorder()
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: {
                TelemetrySnapshot(available: true, proxies: [
                    "steer-route-pool": TelemetryProxyInfo(name: "steer-route-pool", type: "Selector", now: "steer-route-pool-node-1", all: ["steer-route-pool-node-1", "steer-route-pool-auto"]),
                ])
            },
            closeConnection: { _ in },
            selectProxy: { _, _ in },
            testDelay: { group, target in
                recorder.record(group: group, target: target)
                if group != nil { return ["steer-route-pool-node-1": 44] }
                if let target { return [target: 19] }
                return [:]
            }
        ))

        monitor.testRouteDelays(groups: ["steer-route-pool"], targets: ["steer-route-direct"])
        try await waitUntil { !monitor.isTestingDelay && monitor.delayMS(for: "steer-route-pool-node-1") == 44 }
        XCTAssertEqual(recorder.groups, ["steer-route-pool"])
        XCTAssertEqual(recorder.targets, ["steer-route-direct"])
        XCTAssertEqual(monitor.delayMS(for: "steer-route-direct"), 19)
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !(await condition()) {
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                XCTFail("timed out waiting for async condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
