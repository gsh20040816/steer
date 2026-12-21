// SPDX-License-Identifier: GPL-3.0-or-later

import Combine
import XCTest
@testable import SteerApp

private actor RegressionValidationBackend: BackendClient {
    var validateCalls = 0
    var failOverviewState = false
    func incrementValidate() { validateCalls += 1 }
    func setFailOverviewState(_ value: Bool) { failOverviewState = value }

    func componentStatus() async -> SystemComponentsStatus {
        SystemComponentsStatus(installed: true, embeddedInstallerAvailable: false, updateAvailable: false)
    }
    func installSystemComponents() async throws {}
    func uninstallSystemComponents(removeUserData: Bool) async throws {}
    func validate(document: String) async throws -> ValidationResult {
        incrementValidate()
        return ValidationResult(ok: true, errors: [], warnings: [])
    }
    func loadConfiguration() async throws -> ConfigurationSnapshot {
        ConfigurationSnapshot(
            document: #"{"main":{"schema_version":10,"enabled":false},"routes":[{"id":"direct","enabled":true,"kind":"direct"}],"dns_profiles":[{"id":"dns-1","enabled":true,"protocol":"udp","server":"1.1.1.1","server_port":53}],"rules":[{"id":"default","enabled":true,"default":true,"dns_profile":"dns-1","route":"direct"}]}"#,
            revision: "rev-1"
        )
    }
    func save(document: String, expectedRevision: String) async throws -> SaveOutcome {
        SaveOutcome(revision: "rev-2", validation: ValidationResult(ok: true, errors: [], warnings: []))
    }
    func apply(document: String, expectedRevision: String) async throws -> ApplyOutcome {
        ApplyOutcome(
            status: RuntimeStatus(), applied: true, revision: "rev-2", error: "",
            validation: ValidationResult(ok: true, errors: [], warnings: [])
        )
    }
    func status() async throws -> RuntimeStatus { RuntimeStatus() }
    func overviewState() async throws -> OverviewLifecycleState {
        if failOverviewState {
            throw BackendClientError.invalidResponse
        }
        return OverviewLifecycleState(
            saved: OverviewIntentState(
                available: true, enabled: false, counts: OverviewCounts(),
                validation: ValidationResult(ok: true, errors: [], warnings: [])
            ),
            active: RuntimeStatus(),
            pendingApply: false
        )
    }
    func logs() async throws -> String { "" }
    func versions() async throws -> RuntimeVersions { RuntimeVersions() }
    func parseNodes(document: String) async throws -> NodeImportResult { NodeImportResult(nodes: [], skipped: 0) }
    func probe(kind: String, nodeID: String?, routeID: String?, download: Bool) async throws -> ProbeLatestResult {
        throw BackendClientError.helperUnavailable
    }
    func subscriptionStatuses() async throws -> [SubscriptionRuntimeStatus] { [] }
    func updateSubscription(id: String) async throws {}
    func cleanSubscription(id: String, nodeID: String) async throws {}
    func geoCatalog(kind: String) async throws -> [String] { [] }
}

@MainActor
final class UIQualityRegressionTests: XCTestCase {
    func testNormalizedRouteDropsSingleFieldsWhenKindChanges() {
        let route: [String: JSONValue] = [
            "id": .string("route-1"),
            "enabled": .bool(true),
            "kind": .string("wireguard"),
            "tunnel": .string("wg-1"),
            "node": .string("node-1"),
            "nodes": .array([.string("node-1"), .string("node-2")]),
            "udp_node": .string("node-3"),
            "udp_nodes": .array([.string("node-2"), .string("node-3")]),
            "detour": .string("route-0"),
        ]
        let normalized = normalizedObject(route, key: "routes")
        XCTAssertNil(normalized["node"])
        XCTAssertNil(normalized["nodes"])
        XCTAssertNil(normalized["udp_node"])
        XCTAssertNil(normalized["udp_nodes"])
        XCTAssertNil(normalized["detour"])
        XCTAssertEqual(normalized["tunnel"]?.stringValue, "wg-1")
    }

    func testValidationIssueFallbackNeverLeaksRawGoIDsOrEnglishMessages() {
        let rawSamples = [
            ValidationIssue(code: "PORT_COLLISION", objectType: "local_proxy", objectID: "proxy-1234", option: "listen_port", message: "listen address collides with proxy-9999"),
            ValidationIssue(code: "UNKNOWN_CUSTOM", objectType: "route", objectID: "route-abc", option: "node", message: "raw backend failure mentioning route-abc"),
            ValidationIssue(code: "INVALID_FOOBAR", objectType: "node", objectID: "node-xyz", option: "server", message: "invalid node-xyz foobar"),
            ValidationIssue(code: "UNSUPPORTED_BAZ", objectType: "dns_profile", objectID: "dns-xyz", option: "protocol", message: "unsupported dns-xyz"),
            ValidationIssue(code: "UNEXPECTED_FIELD", objectType: "route", objectID: "route-xyz", option: "udp_node", message: "unexpected udp_node on route-xyz"),
            ValidationIssue(code: "REQUIRED_SECRET", objectType: "node", objectID: "node-xyz", option: "password", message: "missing password for node-xyz"),
        ]
        for issue in rawSamples {
            let rendered = DiagnosticsView.validationIssueMessage(issue)
            XCTAssertFalse(rendered.contains("proxy-"))
            XCTAssertFalse(rendered.contains("route-"))
            XCTAssertFalse(rendered.contains("node-"))
            XCTAssertFalse(rendered.contains("dns-"))
            XCTAssertFalse(rendered.contains("raw backend failure"))
        }
    }

    func testCompilerTagDisplayAndRuleDisplayHandleDNSTagsAndHideInternalIDs() {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "main": {"schema_version": 10, "dns_groups": [
            {"profile":"dns-cf","route":"direct","members":["dns-cf"],"strategy":"manual","exit":"direct"}
          ]},
          "nodes": [
            {"id": "node-hk1", "enabled": true, "name": "HK-01", "type": "trojan", "server": "hk.example", "server_port": 443}
          ],
          "routes": [
            {"id": "direct", "enabled": true, "kind": "direct"},
            {"id": "route-hk", "enabled": true, "name": "香港专线", "kind": "single", "node": "node-hk1"}
          ],
          "dns_profiles": [
            {"id": "dns-cf", "enabled": true, "name": "Cloudflare DoH", "protocol": "https", "server": "1.1.1.1", "server_port": 443, "query_route":"route-hk"}
          ],
          "local_proxies": [
            {"id": "proxy-lan", "enabled": true, "name": "局域网代理", "protocol": "mixed", "listen": "127.0.0.1", "listen_port": 1090}
          ]
        }
        """#

        XCTAssertEqual(model.displayName(forCompilerTag: "steer-dns-bootstrap"), "Bootstrap DNS")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-dns-dns-cf-via-route-hk"), "Cloudflare DoH（查询经 香港专线）")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-dns-dns-cf-via-direct"), "Cloudflare DoH（查询经 直连）")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-hk-node-node-hk1"), "香港专线 / HK-01")
        XCTAssertEqual(model.displayName(forCompilerTag: "cfg01ab23"), "未命名出口")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-node-node-missing"), "未命名节点")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-route-missing"), "未命名路由")

        let dnsRuleDisplay = model.formatRuleDisplay(
            rule: "server=steer-dns-dns-cf-via-route-hk => route(steer-route-route-hk)",
            payload: ""
        )
        XCTAssertEqual(dnsRuleDisplay, "server=Cloudflare DoH（查询经 香港专线）")
        XCTAssertFalse(dnsRuleDisplay.contains("steer-dns-"))
        XCTAssertFalse(dnsRuleDisplay.contains("dns-cf"))
        XCTAssertFalse(dnsRuleDisplay.contains("route-hk"))

        let cfgDisplay = model.formatRuleDisplay(rule: "outbound=cfg01ab23", payload: "")
        XCTAssertFalse(cfgDisplay.contains("cfg01ab23"))
    }

    func testQuickRuleCreationFromLiveConnectionInsertsBeforeDefaultAndMarksDirty() throws {
        let model = AppModel()
        model.rawJSON = #"""
        {
          "main": {"schema_version": 10, "enabled": true},
          "nodes": [{"id": "node-1", "enabled": true, "name": "Node 1", "type": "socks", "server": "127.0.0.1", "server_port": 1080}],
          "routes": [
            {"id": "direct", "enabled": true, "kind": "direct"},
            {"id": "route-proxy", "enabled": true, "name": "Proxy", "kind": "single", "node": "node-1"}
          ],
          "dns_profiles": [
            {"id": "dns-off", "enabled": false, "name": "Off", "protocol": "udp", "server": "8.8.8.8", "server_port": 53},
            {"id": "dns-main", "enabled": true, "name": "Main DNS", "protocol": "udp", "server": "1.1.1.1", "server_port": 53}
          ],
          "rules": [
            {"id": "default", "enabled": true, "default": true, "name": "Default", "dns_profile": "dns-main", "route": "direct"}
          ]
        }
        """#
        model.isDirty = false

        let domainConn = LiveConnectionItem(
            id: "c1", host: "api.example.com", destinationIP: "93.184.216.34", destinationPort: "443",
            sourceIP: "127.0.0.1", network: "TCP", rule: "final", rulePayload: "",
            chains: ["direct"], download: 100, upload: 50, start: ""
        )
        XCTAssertTrue(model.createQuickRule(for: domainConn, direct: false))
        XCTAssertTrue(model.isDirty)

        let ipConn = LiveConnectionItem(
            id: "c2", host: "", destinationIP: "1.2.3.4", destinationPort: "443",
            sourceIP: "127.0.0.1", network: "UDP", rule: "final", rulePayload: "",
            chains: ["direct"], download: 10, upload: 10, start: ""
        )
        XCTAssertTrue(model.createQuickRule(for: ipConn, direct: true))

        let ipv6Conn = LiveConnectionItem(
            id: "c3", host: "[2001:db8::1]", destinationIP: "2001:db8::1", destinationPort: "443",
            sourceIP: "::1", network: "TCP", rule: "final", rulePayload: "",
            chains: ["direct"], download: 10, upload: 10, start: ""
        )
        XCTAssertTrue(model.createQuickRule(for: ipv6Conn, direct: true))

        let root = try JSONDecoder().decode(JSONValue.self, from: Data(model.rawJSON.utf8)).objectValue!
        let rules = root["rules"]!.arrayValue!.compactMap(\.objectValue)
        XCTAssertEqual(rules.count, 4)
        XCTAssertEqual(rules[0]["route"]?.stringValue, "route-proxy")
        XCTAssertEqual(rules[0]["dns_profile"]?.stringValue, "dns-main")
        XCTAssertEqual(rules[0]["domain_match"]?.arrayValue?.compactMap(\.stringValue), ["full:api.example.com"])
        XCTAssertEqual(rules[1]["route"]?.stringValue, "direct")
        XCTAssertEqual(rules[1]["dns_profile"]?.stringValue, "dns-main")
        XCTAssertEqual(rules[1]["ip_match"]?.arrayValue?.compactMap(\.stringValue), ["1.2.3.4/32"])
        XCTAssertEqual(rules[2]["ip_match"]?.arrayValue?.compactMap(\.stringValue), ["2001:db8::1/128"])
        XCTAssertEqual(rules[3]["default"]?.boolValue, true)

        let emptyModel = AppModel()
        emptyModel.rawJSON = #"{"main":{"schema_version":10},"routes":[{"id":"direct","enabled":true,"kind":"direct"}],"dns_profiles":[],"rules":[]}"#
        XCTAssertNotNil(emptyModel.quickRuleUnavailableReason(for: domainConn, direct: true))
        XCTAssertFalse(emptyModel.createQuickRule(for: domainConn, direct: false))
    }

    func testTelemetryMonitorResetClearsRatesAndConnections() {
        let monitor = TelemetryMonitor()
        monitor.available = true
        monitor.downRateBps = 2048
        monitor.upRateBps = 1024
        monitor.connections = [
            LiveConnectionItem(
                id: "1", host: "example.com", destinationIP: "1.1.1.1", destinationPort: "443",
                sourceIP: "127.0.0.1", network: "TCP", rule: "", rulePayload: "",
                chains: [], download: 10, upload: 20, start: ""
            )
        ]

        monitor.proxies = [
            "steer-route-r1": TelemetryProxyInfo(
                name: "steer-route-r1",
                type: "Selector",
                now: "steer-route-r1-auto",
                all: ["steer-route-r1-node-n1", "steer-route-r1-auto"],
                delayMS: 42
            )
        ]

        monitor.resetUnavailableState()

        XCTAssertFalse(monitor.available)
        XCTAssertEqual(monitor.downRateBps, 0)
        XCTAssertEqual(monitor.upRateBps, 0)
        XCTAssertTrue(monitor.connections.isEmpty)
        XCTAssertTrue(monitor.proxies.isEmpty)
    }

    func testCleanInitialOverviewValidationRunsOnceWithoutLockingAndSkipsWhenDirty() async throws {
        let backend = RegressionValidationBackend()
        let model = AppModel(backend: backend)
        model.loadInitialState()
        while !model.hasInitializedDraft || model.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Dirty draft must not trigger auto validation on tab switch
        model.markDirty()
        XCTAssertNil(model.validation)
        model.validateCleanInitialDraftIfNeeded()
        try await Task.sleep(nanoseconds: 30_000_000)
        var calls = await backend.validateCalls
        XCTAssertEqual(calls, 0)

        // Clean initialized draft with nil validation validates once without setting isBusy
        let cleanBackend = RegressionValidationBackend()
        await cleanBackend.setFailOverviewState(true)
        let cleanModel = AppModel(backend: cleanBackend)
        cleanModel.loadInitialState()
        while !cleanModel.hasInitializedDraft || cleanModel.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(cleanModel.isDirty)
        XCTAssertNil(cleanModel.validation)

        cleanModel.validateCleanInitialDraftIfNeeded()
        XCTAssertFalse(cleanModel.isBusy, "auto overview validation must never lock UI")
        for _ in 0..<20 where cleanModel.validation == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cleanModel.validation?.ok, true)
        calls = await cleanBackend.validateCalls
        XCTAssertEqual(calls, 1)

        // Switching tabs again after clearing validation must not re-run auto validation
        cleanModel.validation = nil
        cleanModel.validateCleanInitialDraftIfNeeded()
        try await Task.sleep(nanoseconds: 30_000_000)
        calls = await cleanBackend.validateCalls
        XCTAssertEqual(calls, 1)
    }

    func testLocalizedNodeFieldsAndSourceMACReasonContainNoUntranslatedHoldouts() {
        let previouslyEnglishKeys = [
            "security", "alter_id", "network", "packet_encoding", "flow",
            "transport_host", "service_name", "udp_relay_mode", "udp_over_stream",
            "zero_rtt_handshake", "heartbeat", "quic_congestion_control",
            "insecure_concurrency", "private_key", "host_key", "host_key_algorithms",
            "reality_public_key", "reality_short_id",
        ]
        for key in previouslyEnglishKeys {
            let field = SteerUISpec.contract.nodeFields.first { $0.key == key }
            let localized = localizedFieldOptionLabel(key, fallback: field?.label)
            XCTAssertNotEqual(localized, field?.label, "Expected localized Chinese label for \(key)")
        }
        let reason = localizedSourceMACReason(SteerUISpec.contract.platformCapabilities["macos"]?.sourceMACReason)
        XCTAssertFalse(reason.contains("does not expose"))
    }

    func testNavigationStateChangesDoNotTriggerAppModelObjectWillChange() {
        let model = AppModel()
        var modelChanges = 0
        var navigationChanges = 0
        let cancellables = [
            model.objectWillChange.sink { modelChanges += 1 },
            model.navigation.objectWillChange.sink { navigationChanges += 1 },
        ]
        defer { _ = cancellables }

        model.navigation.selectedPage = .rules
        model.navigation.rulesSubTab = .nodes
        model.navigation.diagnosticsSubTab = .network
        model.navigation.settingsSubTab = .system
        model.navigateToDestination("routes")

        XCTAssertEqual(modelChanges, 0)
        XCTAssertEqual(navigationChanges, 6)
        XCTAssertEqual(model.selectedPage, .rules)
        XCTAssertEqual(model.rulesSubTab, .routes)
    }

    func testUnchangedSubscriptionNodesRefreshSkipsAppModelNotification() async throws {
        let backend = RegressionValidationBackend()
        let model = AppModel(backend: backend)
        model.loadInitialState()
        while !model.hasInitializedDraft || model.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        _ = model.nodeItems
        _ = model.draftItems(for: "routes")
        let decodeCountBefore = model.draftDecodeCount

        var modelChanges = 0
        let cancellable = model.objectWillChange.sink { modelChanges += 1 }
        defer { _ = cancellable }

        model.refreshSubscriptionNodes()
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(modelChanges, 0)
        XCTAssertEqual(model.draftDecodeCount, decodeCountBefore)
        XCTAssertEqual(model.subscriptionNodeInventory, .empty)
    }

    func testNoOpRawDraftUpdateDoesNotMarkDraftDirty() {
        let model = AppModel()
        model.rawJSON = #"{"main":{"schema_version":10,"log_level":"warn"}}"#
        model.isDirty = false

        model.updateRawDraft(model.rawJSON)

        XCTAssertFalse(model.isDirty)
    }
}
