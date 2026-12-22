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
    private func campusModel() -> AppModel {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "wireguard_tunnels": [{"id":"t1","name":"wg-101","enabled":true}],
          "routes": [
            {"id":"local","kind":"direct","enabled":true},
            {"id":"wg-route","kind":"wireguard","tunnel":"t1","enabled":true},
            {"id":"campus","name":"校园网","kind":"selector","members":["local","wg-route"],
             "enabled":true,"source_subscription":"managed"}
          ],
          "rules": [{"id":"r","enabled":true,"domain_match":["example.edu"],"route":"campus"}]
        }
        """#
        return model
    }

    private func localSelectorModel() -> AppModel {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "subscriptions": [{"id":"provider","mode":"policy","enabled":true}],
          "nodes": [{"id":"n1","name":"备用","enabled":true}],
          "routes": [
            {"id":"d","kind":"direct","enabled":true},
            {"id":"w","kind":"wireguard","name":"办公室","enabled":true,"source_subscription":"provider"},
            {"id":"p","kind":"single","name":"代理 A","node":"n1","enabled":true},
            {"id":"q","kind":"single","node":"n1","enabled":true},
            {"id":"reject","kind":"block","enabled":true},
            {"id":"off","kind":"single","enabled":false},
            {"id":"udp","kind":"single","node":"n1","udp_nodes":["n1"],"enabled":true}
          ],
          "rules": []
        }
        """#
        return model
    }

    private func localGroup(_ ids: [String], id: String = "out") -> [String: JSONValue] {
        ["id": .string(id), "kind": .string("selector"), "name": .string("手选"),
         "enabled": .bool(true), "members": .array(ids.map(JSONValue.string))]
    }

    func testEditableSelectorSupportsMultipleExitsAndProtectsReferences() throws {
        let model = localSelectorModel()
        XCTAssertEqual(model.selectorCandidates(excluding: "out").map(\.identifier), ["d", "w", "p", "q"])
        let group = localGroup(["d", "w", "p", "q"])
        XCTAssertTrue(model.appendDraftItem(to: "routes", object: group))
        let index = try XCTUnwrap(model.draftItems(for: "routes").last?.index)
        let selector = try XCTUnwrap(model.routeSelector(in: group))
        XCTAssertEqual(selector.members.map(\.label), ["直连 (DIRECT)", "WireGuard · 办公室", "代理 · 代理 A", "代理 · 备用"])
        XCTAssertEqual(model.deletionReferences(for: "routes", at: 2).map(\.sourceID), ["out"])
        XCTAssertEqual(model.deletionReferences(for: "subscriptions", at: 0).map(\.sourceID), ["out"])
        XCTAssertFalse(model.replaceDraftItem(in: "subscriptions", at: 0, object: ["id": .string("provider")]))
        let initial = model.rawJSON
        model.removeDraftItem(from: "subscriptions", at: 0)
        model.removeDraftItem(from: "routes", at: 2)
        model.setDraftItemEnabled(in: "routes", identifiedBy: "p", enabled: false)
        var proxy = try XCTUnwrap(model.draftItemObject(for: "routes", at: 2))
        proxy["udp_node"] = .string("n1")
        XCTAssertFalse(model.replaceDraftItem(in: "routes", at: 2, object: proxy))
        XCTAssertEqual(model.rawJSON, initial)

        let reordered = localGroup(["q", "p", "d"])
        XCTAssertTrue(model.replaceDraftItem(in: "routes", at: index, object: reordered))
        XCTAssertEqual(model.draftItems(for: "routes").last?.detail, "代理 · 备用（默认） / 代理 · 代理 A / 直连 (DIRECT)")
        XCTAssertNil(model.deletionBlockReason(for: "subscriptions", at: 0))
        XCTAssertTrue(model.appendDraftItem(to: "rules", object: ["id": .string("rule"), "route": .string("out")]))
        XCTAssertNotNil(model.deletionBlockReason(for: "routes", at: index))
        model.removeDraftItem(from: "rules", at: 0)
        model.removeDraftItem(from: "routes", at: index)
        XCTAssertFalse(model.isSelectorMember("p"))
    }

    func testInvalidSelectorMembersAndStaleFieldsAreRejected() throws {
        let model = localSelectorModel()
        for ids in [[], ["d"], ["d", "d"], ["d", "out"], ["d", "off"], ["d", "reject"], ["d", "udp"], ["d", "unknown"]] {
            XCTAssertFalse(model.appendDraftItem(to: "routes", object: localGroup(ids)), "\(ids)")
        }
        var group = localGroup(["d", "p"])
        group["node"] = .string("n1")
        group["tunnel"] = .string("t1")
        group["detour"] = .string("q")
        let clean = normalizedObject(group, key: "routes")
        for key in ["node", "tunnel", "detour"] { XCTAssertNil(clean[key]) }
        XCTAssertTrue(model.appendDraftItem(to: "routes", object: clean))
        XCTAssertFalse(model.appendDraftItem(to: "routes", object: localGroup(["out", "q"], id: "nested")))
        group["kind"] = .string("single")
        XCTAssertNil(normalizedObject(group, key: "routes")["members"])
    }

    func testSelectingFourthExitWaitsForRuntimeAndLocksOnlyPendingGroup() async throws {
        let model = localSelectorModel()
        let group = localGroup(["d", "w", "p", "q"])
        XCTAssertTrue(model.appendDraftItem(to: "routes", object: group))
        let selector = try XCTUnwrap(model.routeSelector(in: group))
        let original = model.rawJSON
        let tags = selector.members.map(\.tag)
        let actor = FakeTelemetryActor()
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { await actor.fetch() }, closeConnection: { _ in },
            selectProxy: { await actor.recordSelect(group: $0, target: $1) }
        ))
        monitor.available = true
        monitor.proxies[selector.group] = .init(type: "Selector", now: tags[0], all: tags)
        await actor.enqueue(.init(available: true, proxies: [
            selector.group: .init(type: "Selector", now: tags[3], all: tags)
        ]))
        monitor.selectRoute(selector, target: tags[3], connected: true)
        monitor.selectRoute(selector, target: tags[1], connected: true)
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), tags[0])
        XCTAssertEqual(monitor.pendingSelections, [selector.group])
        try await waitUntil { monitor.pendingSelections.isEmpty }
        let calls = await actor.selectCalls
        XCTAssertEqual(calls.map(\.target), [tags[3]])
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), tags[3])
        XCTAssertNil(monitor.selectionErrors[selector.group])
        XCTAssertEqual(model.rawJSON, original)
    }

    func testSelectionFailuresKeepConfirmedChoiceAndAllowRetry() async throws {
        let model = localSelectorModel()
        let selector = try XCTUnwrap(model.routeSelector(in: localGroup(["d", "w", "p"])))
        let tags = selector.members.map(\.tag)
        let actor = FakeTelemetryActor()
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { await actor.fetch() }, closeConnection: { _ in },
            selectProxy: { _, target in
                if target == tags[1] { throw URLError(.cannotConnectToHost) }
            }
        ))
        monitor.available = true
        monitor.proxies[selector.group] = .init(type: "Selector", now: tags[0], all: tags)
        monitor.selectRoute(selector, target: tags[1], connected: true)
        try await waitUntil { monitor.pendingSelections.isEmpty }
        XCTAssertNotNil(monitor.selectionErrors[selector.group])
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), tags[0])
        await actor.enqueue(.init(available: true, proxies: monitor.proxies))
        monitor.selectRoute(selector, target: tags[2], connected: true)
        try await waitUntil { monitor.pendingSelections.isEmpty }
        XCTAssertNotNil(monitor.selectionErrors[selector.group])
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), tags[0])
        await actor.enqueue(.init(available: true, proxies: [
            selector.group: .init(type: "Selector", now: tags[2], all: tags)
        ]))
        monitor.selectRoute(selector, target: tags[2], connected: true)
        try await waitUntil { monitor.pendingSelections.isEmpty }
        XCTAssertNil(monitor.selectionErrors[selector.group])
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), tags[2])
    }

    func testRuleSummaryShowsOnlyApplicableDNSDecision() throws {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "routes":[{"id":"r","kind":"direct","name":"Local"}],
          "dns_profiles":[{"id":"dns","name":"Office"}],
          "rules":[
            {"id":"ip","ip_match":["192.0.2.1/32"],"route":"r","dns_profile":"dns"},
            {"id":"host","domain_match":["full:example.com"],"route":"r","dns_profile":"dns"}
          ]
        }
        """#
        let rules = model.draftItems(for: "rules")
        let ip = try XCTUnwrap(rules.first { $0.identifier == "ip" })
        let host = try XCTUnwrap(rules.first { $0.identifier == "host" })
        XCTAssertTrue(ip.detail.contains("DNS 由后续规则决定"))
        XCTAssertFalse(ip.detail.contains("Office"))
        XCTAssertTrue(host.detail.contains("DNS Office"))
        XCTAssertFalse(host.detail.contains("后续规则"))
    }

    func testRuleOutletsShareOneControlAndIncludeDefaultAndUDP() {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "nodes":[{"id":"a","name":"A"},{"id":"b","name":"B"}],
          "routes":[
            {"id":"d","kind":"direct"},{"id":"w","kind":"wireguard","name":"WG"},
            {"id":"s","kind":"selector","members":["d","w"]},
            {"id":"p","kind":"single","nodes":["a","b"],"udp_nodes":["a","b"],"selection":"auto"}
          ],
          "rules":[
            {"id":"domain","name":"域名","route":"s"},{"id":"ip","name":"IP","route":"s"},
            {"id":"off","route":"s","enabled":false},{"id":"fixed","route":"w"},
            {"id":"final","default":true,"route":"p"}
          ]
        }
        """#
        let outlets = model.ruleOutlets
        XCTAssertEqual(outlets.map(\.id), ["steer-route-s","steer-route-p","steer-route-p-udp"])
        XCTAssertEqual(outlets.first?.rules, ["域名","IP"])
        XCTAssertEqual(outlets.map(\.defaultLabel), ["直连 (DIRECT)","自动选优","自动选优"])
        XCTAssertEqual(outlets.last?.selector.members.map(\.tag), [
            "steer-route-p-udp-node-a", "steer-route-p-udp-node-b", "steer-route-p-udp-auto"
        ])
    }

    func testManagedSelectorLabelsAndDraftProtection() throws {
        let model = campusModel()
        let initial = model.rawJSON
        let object = try XCTUnwrap(model.draftItemObject(for: "routes", at: 2))
        let selector = try XCTUnwrap(model.routeSelector(in: object))
        XCTAssertEqual(selector.group, "steer-route-campus")
        XCTAssertEqual(selector.members.map(\.tag), ["steer-route-local", "steer-route-wg-route"])
        XCTAssertEqual(selector.members.map(\.label), ["直连 (DIRECT)", "WireGuard · wg-101"])
        XCTAssertEqual(model.draftItems(for: "routes").last?.detail, "直连 (DIRECT)（默认） / WireGuard · wg-101")
        XCTAssertTrue(model.draftItems(for: "rules").first?.detail.contains("路由 校园网") == true)
        XCTAssertEqual(normalizedObject(object, key: "routes")["members"]?.arrayValue?.compactMap(\.stringValue),
                       ["local", "wg-route"])
        XCTAssertFalse(model.replaceDraftItem(in: "routes", at: 2, object: ["kind": .string("single")]))
        XCTAssertFalse(model.replaceDraftItem(in: "routes", at: 1, object: [
            "id": .string("wg-route"), "kind": .string("single")
        ]))
        model.setDraftItemEnabled(in: "routes", identifiedBy: "campus", enabled: false)
        model.setDraftItemEnabled(in: "routes", at: 1, enabled: false)
        XCTAssertEqual(model.deletionReferences(for: "routes", at: 1).map(\.sourceID), ["campus"])
        model.removeDraftItem(from: "routes", at: 1)
        model.removeDraftItem(from: "routes", at: 2)
        XCTAssertEqual(model.rawJSON, initial)
    }

    func testRouteSelectorOnlySwitchesLiveMembersWithoutEditingDraft() async throws {
        let model = campusModel()
        let initial = model.rawJSON
        let object = try XCTUnwrap(model.draftItemObject(for: "routes", at: 2))
        let selector = try XCTUnwrap(model.routeSelector(in: object))
        let direct = "steer-route-local"
        let wg = "steer-route-wg-route"
        let actor = FakeTelemetryActor()
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { await actor.fetch() },
            closeConnection: { _ in },
            selectProxy: { await actor.recordSelect(group: $0, target: $1) }
        ))
        let live = TelemetryProxyInfo(type: "Selector", now: direct, all: [direct, wg])
        monitor.proxies[selector.group] = live
        XCTAssertNil(monitor.activeTarget(for: selector, connected: true))
        monitor.selectRoute(selector, target: wg, connected: true)
        monitor.available = true
        XCTAssertNil(monitor.activeTarget(for: selector, connected: false))
        monitor.selectRoute(selector, target: wg, connected: false)
        monitor.proxies[selector.group] = .init(type: "Selector", now: direct, all: [direct, "old-wg"])
        XCTAssertNil(monitor.activeTarget(for: selector, connected: true))
        monitor.selectRoute(selector, target: wg, connected: true)
        monitor.proxies[selector.group] = live
        monitor.selectRoute(selector, target: direct, connected: true)
        monitor.selectRoute(selector, target: "unknown", connected: true)
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), direct)
        await actor.enqueue(TelemetrySnapshot(available: true, proxies: [
            selector.group: .init(type: "Selector", now: wg, all: [direct, wg])
        ]))
        monitor.selectRoute(selector, target: wg, connected: true)
        try await waitUntil { monitor.pendingSelections.isEmpty }
        let calls = await actor.selectCalls
        XCTAssertEqual(calls.map { $0.group }, ["steer-route-campus"])
        XCTAssertEqual(calls.map { $0.target }, [wg])
        XCTAssertEqual(monitor.activeTarget(for: selector, connected: true), wg)
        XCTAssertEqual(model.rawJSON, initial)
    }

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

extension NodePoolAndTelemetryTests {
    private func testFlow(_ inbound: String, network: String = "TCP") -> LiveConnectionItem {
        LiveConnectionItem(id: "flow", host: "test.example", destinationIP: "192.0.2.7",
                           destinationPort: "443", sourceIP: "198.18.0.1", network: network,
                           rule: "final", rulePayload: "", chains: [], download: 0, upload: 0, start: "now",
                           sourcePort: "49152", inbound: inbound)
    }

    func testOwnerSearchAndPrivacy() throws {
        let o = try XCTUnwrap(ConnectionOwner(
            executable: "/Users/example/Example Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Worker (Network)",
            pid: 2358))
        XCTAssertEqual(o.label, "Example Browser")
        XCTAssertEqual(o.process, "Worker (Network)")
        XCTAssertEqual(ConnectionOwner(executable: "/usr/bin/curl", pid: 1)?.label, "curl")
        XCTAssertNil(ConnectionOwner(executable: "501", pid: 2))
        let item = testFlow("tun/steer-tun")
        for text in ["BROWSER", "worker", "2358", "198.18.0.1:49152", "192.0.2.7", "test.example"] {
            XCTAssertTrue(item.matches(text, owner: o))
        }
        XCTAssertFalse(item.matches("/Users", owner: o))
        XCTAssertFalse(item.matches("Helper", owner: o))
        XCTAssertFalse(item.matches("Browser", owner: nil))
        let raw = try JSONDecoder().decode(TelemetrySnapshot.RawConnection.self, from: Data(#"{"id":"old"}"#.utf8))
        XCTAssertEqual(raw.sourcePort, "")
        XCTAssertEqual(raw.inbound, "")
    }

    func testSDKSocketInfoDecoding() throws {
        var info = socket_info()
        info.soi_family = AF_INET
        info.soi_protocol = IPPROTO_TCP
        info.soi_kind = Int32(SOCKINFO_TCP)
        var inet = in_sockinfo()
        inet.insi_vflag = UInt8(INI_IPV4)
        inet.insi_lport = Int32(UInt16(49152).bigEndian)
        inet.insi_fport = Int32(UInt16(443).bigEndian)
        inet.insi_laddr.ina_46.i46a_addr4.s_addr = inet_addr("127.0.0.1")
        info.soi_proto.pri_tcp.tcpsi_ini = inet
        let tcp = try XCTUnwrap(ConnectionOwners.decode(info, pid: 42))
        XCTAssertEqual(tcp.0, "TCP")
        XCTAssertEqual(tcp.1, 49152)
        XCTAssertEqual(tcp.2.local, ConnectionOwners.address("127.0.0.1"))
        XCTAssertEqual(tcp.2.remotePort, 443)
        info.soi_family = AF_INET6
        info.soi_protocol = IPPROTO_UDP
        info.soi_kind = Int32(SOCKINFO_IN)
        inet.insi_vflag = UInt8(INI_IPV6)
        inet.insi_laddr.ina_6 = in6addr_loopback
        info.soi_proto.pri_in = inet
        let udp = try XCTUnwrap(ConnectionOwners.decode(info, pid: 42))
        XCTAssertEqual(udp.0, "UDP")
        XCTAssertEqual(udp.2.local, ConnectionOwners.address("::1"))
        info.soi_proto.pri_in.insi_fport = 0
        XCTAssertNil(ConnectionOwners.decode(info, pid: 42))
    }

    func testSocketTupleExcludesWrongPeerAndAmbiguity() throws {
        let q = try XCTUnwrap(ConnectionOwners.Query(testFlow("tun/steer-tun")))
        let dst = try XCTUnwrap(q.destination)
        let a = ConnectionOwners.Socket(local: q.source, remote: dst, remotePort: 443, pid: 42)
        let b = ConnectionOwners.Socket(local: q.source, remote: dst, remotePort: 443, pid: 56)
        let c = ConnectionOwners.Socket(local: q.source, remote: dst, remotePort: 444, pid: 56)
        XCTAssertEqual(ConnectionOwners.matchingPID(q, sockets: [c, a]), 42)
        XCTAssertNil(ConnectionOwners.matchingPID(q, sockets: [a, b]))
        XCTAssertNil(ConnectionOwners.Query(testFlow("wireguard/steer-wg-phone")))
        XCTAssertTrue(testFlow("wireguard/steer-wg-phone").isRemotePeer)
        var v6 = LiveConnectionItem(id: "s", host: "", destinationIP: "2001:db8::2",
                                    destinationPort: "443", sourceIP: "2001:db8::1", network: "UDP",
                                    rule: "", rulePayload: "", chains: [], download: 0, upload: 0,
                                    start: "", sourcePort: "65000", inbound: "tun")
        XCTAssertEqual(v6.sourceDisplay, "[2001:db8::1]:65000")
        let u = try XCTUnwrap(ConnectionOwners.Query(v6))
        XCTAssertEqual(ConnectionOwners.matchingPID(u, sockets: [
            .init(local: u.source, remote: try XCTUnwrap(u.destination), remotePort: 443, pid: 90)
        ]), 90)
        v6.sourcePort = "0"
        XCTAssertNil(ConnectionOwners.Query(v6))
    }

    func testDownloadOptionsIndependentOfNodesAndRules() throws {
        let model = localSelectorModel()
        let options = model.subscriptionDownloadOptions
        XCTAssertEqual(Set(options.map(\.id)), ["d", "w", "p", "q", "udp"])
        XCTAssertNil(model.downloadBlock(route: "d", automatic: "w"))
        XCTAssertNotNil(model.downloadBlock(route: "w", automatic: ""))
        XCTAssertNotNil(model.downloadBlock(route: "", automatic: "w"))
        XCTAssertNil(model.downloadBlock(route: "", automatic: ""))
        model.runtime.healthy = true
        XCTAssertNil(model.downloadBlock(route: "p", automatic: "w"))
        XCTAssertNotNil(model.downloadBlock(route: "missing", automatic: ""))
        let req = IncomingSubscriptionImport(url: "https://private.example/feed", host: "private.example",
                                             suggestedName: "Private", mode: "nodes")
        model.confirmIncomingSubscriptionImport(request: req, name: "Private", mode: "nodes",
            replaceExistingID: nil, saveAndSyncImmediately: false, downloadRoute: "w")
        let item = try XCTUnwrap(model.draftItems(for: "subscriptions").last)
        XCTAssertEqual(model.subscriptionDownloadID(item), "w")
        XCTAssertEqual(model.subscriptionDownloadLabel(item), "WireGuard · 办公室")
        XCTAssertEqual(model.selectedRuleSource, "provider")
        XCTAssertTrue(model.subscriptionScope(item).nodes)
        model.confirmIncomingSubscriptionImport(request: req, name: "Private", mode: "nodes",
            replaceExistingID: item.identifier, saveAndSyncImmediately: false, downloadRoute: "")
        model.subscriptionRuntime = try JSONDecoder().decode([SubscriptionRuntimeStatus].self, from: Data("""
        [{"id":"\(item.identifier)","url":"https://private.example/feed","enabled":true,"automatic_route":"w"}]
        """.utf8))
        XCTAssertEqual(model.subscriptionDownloadLabel(item), "自动 · WireGuard · 办公室")
        XCTAssertEqual(model.automaticDownloadID(id: item.identifier, url: "https://new.example/"), "")
    }
}
