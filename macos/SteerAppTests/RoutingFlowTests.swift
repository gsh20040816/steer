// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SteerApp

@MainActor
final class RoutingFlowTests: XCTestCase {
    private func graph(_ json: String) -> RoutingGraph {
        let model = AppModel()
        model.rawJSON = json
        return RoutingGraph(model: model)
    }

    func testCompactPolicyPreservesWGPrecedenceCampusAndDirectMembers() throws {
        let model = AppModel()
        model.rawJSON = #"""
        {"routes":[{"id":"a","kind":"wireguard","name":"A","tunnel":"t1"},
                   {"id":"b","kind":"wireguard","name":"B","tunnel":"t2"},
                   {"id":"campus","name":"校园网","kind":"selector","members":["d","b"]},
                   {"id":"d","kind":"direct"},{"id":"p","kind":"single","node":"n"}],
         "rules":[{"id":"1","source_subscription":"s","route":"a","domain_match":["full:a.example"]},
                  {"id":"2","source_subscription":"s","route":"b","ip_match":["10.8.0.0/24"]},
                  {"id":"3","source_subscription":"s","route":"a","ip_match":["10.200.64.0/24","10.200.65.0/24"]},
                  {"id":"4","source_subscription":"s","route":"b","ip_match":["10.200.64.0/22"]},
                  {"id":"5","source_subscription":"s","route":"campus","domain_match":["campus.example"]},
                  {"id":"6","source_subscription":"s","route":"campus","ip_match":["10.3.4.5/32"]},
                  {"id":"7","source_subscription":"s","route":"d","domain_match":["local.example"]},
                  {"id":"8","source_subscription":"s","route":"d","ip_match":["10.8.0.2/32"]},
                  {"id":"9","source_subscription":"s","route":"d","domain_match":["geosite:cn"]},
                  {"id":"10","source_subscription":"s","route":"d","ip_match":["geoip:cn"]},
                  {"id":"11","source_subscription":"s","route":"p","default":true}]}
        """#
        let raw = model.rawJSON
        let flow = model.routingGraph
        XCTAssertEqual(flow.steps.map(\.title), ["A", "B", "校园网", "直连", "其他流量"])
        XCTAssertEqual(flow.steps.map { $0.members.map(\.index) }, [[0,2],[1,3],[4,5],[6,7,8,9],[10]])
        XCTAssertEqual(flow.steps[3].summary, "域名 1 · 网段 1 · 规则集 2")
        XCTAssertEqual(flow.groups.map { $0.ruleIDs.count }, [2,2,2,4,1])
        XCTAssertEqual(flow.groups[0].choices.first?.site?.suggested, "https://a.example/")
        XCTAssertEqual(flow.groups[2].choices.last?.site?.id, flow.groups[1].choices.first?.site?.id)
        XCTAssertEqual(model.rawJSON, raw)
        model.rawJSON = #"{"rules":[]}"#
        XCTAssertTrue(model.routingGraph.steps.isEmpty)
    }

    func testCompactionStopsAtPotentiallyConflictingRulesAndDifferentSources() {
        for middle in [#""ip_match":["10.0.0.0/23"]"#, #""domain_match":["x.test"]"#,
                       #""ip_match":["geoip:cn"]"#, #""ip_match":["192.0.2.0/24"],"port":[443]"#,
                       #""ip_match":["192.0.2.0/24"],"dns_profile":"other""#] {
            let flow = graph(#"""
            {"routes":[{"id":"a","kind":"wireguard"},{"id":"b","kind":"wireguard"}],
             "rules":[{"id":"1","source_subscription":"s","route":"a","domain_match":["a.test"]},
                      {"id":"2","source_subscription":"s","route":"b",\#(middle)},
                      {"id":"3","source_subscription":"s","route":"a","ip_match":["10.0.1.0/24"]},
                      {"id":"4","source_subscription":"other","route":"a","ip_match":["10.0.2.0/24"]},
                      {"id":"5","source_subscription":"other","route":"a","default":true}]}
            """#)
            XCTAssertEqual(flow.steps.count, 5)
        }
    }

    func testTunnelTargetOnlyUsesOriginInAllowedNetwork() {
        let sub: [String: JSONValue] = [
            "url": .string("https://feed.test:8443/path/private?q=test"),
            "dns_hosts": .object(["feed.test": .array([.string("10.8.0.3")])])
        ]
        let domains = ["domain:private.test"]
        let origin = TunnelTestSite.suggest(subscription: sub, domains: domains, allowed: ["10.8.0.0/24"])
        XCTAssertEqual(origin, "https://feed.test:8443/")
        XCTAssertEqual(TunnelTestSite.suggest(subscription: sub, domains: domains, allowed: ["fd01::/64"]), "https://private.test/")
        let site = TunnelTestSite(id: "w", routeID: "r", name: "W", suggested: origin, allowed: ["fd01::/64"])
        XCTAssertTrue(site.accepts("https://[fd01::2]/test.bin", download: true))
        XCTAssertFalse(site.accepts("https://[fd02::2]/test.bin", download: true))
        XCTAssertFalse(site.accepts("https://x.test/", download: true))
        XCTAssertFalse(site.accepts("https://x.test/path?token=a", download: false))
        XCTAssertFalse(site.accepts("https://me:pass@x.test/file", download: true))
        XCTAssertEqual(site.probe(download: true, settings: [:]).target, "")
        XCTAssertNotEqual(site.probe(download: true, settings: [:]).key, site.probe(download: false, settings: [:]).key)
    }

    func testLiveSelectionCanCompleteDuringSlowProbe() async throws {
        let proxy = TelemetryProxyInfo(type: "Selector", now: "w", all: ["d","w"])
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available: true, proxies: ["s": proxy]) },
            closeConnection: { _ in XCTFail() },
            selectProxy: { group, tag in
                XCTAssertEqual(group, "s")
                XCTAssertEqual(tag, "w")
            },
            testDelay: { _, _ in
                try await Task.sleep(nanoseconds: 250_000_000)
                return ["p": 250]
            }))
        monitor.available = true
        monitor.proxies["s"] = .init(type: "Selector", now: "d", all: ["d","w"])
        monitor.testRouteDelays(groups: [], targets: ["p"])
        for _ in 0..<20 where monitor.runningDelayTags.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        monitor.selectProxy(group: "s", target: "w")
        for _ in 0..<50 where !monitor.pendingSelections.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(monitor.proxies["s"]?.now, "w")
        XCTAssertTrue(monitor.selectionErrors.isEmpty)
        XCTAssertTrue(monitor.isTestingDelay)
        for _ in 0..<100 where monitor.isTestingDelay { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(monitor.delayMS(for: "p"), 250)
    }

    func testQueueAcceptsMoreDelaysAndTunnelJobsDuringOtherTests() async throws {
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available: true) }, closeConnection: { _ in },
            selectProxy: { _, _ in XCTFail() },
            testTunnel: { probe in
                try await Task.sleep(nanoseconds: 50_000_000)
                return probe.download ? "4.0 Mbps" : "33 ms"
            },
            testDelay: { _, tag in
                try await Task.sleep(nanoseconds: 50_000_000)
                return [tag ?? "missing": 32]
            }))
        monitor.available = true
        for i in 1...8 { monitor.testRouteDelays(groups: [], targets: ["n\(i)", "n\(i)"]) }
        let download = TunnelProbe(routeID: "r", tunnelID: "w", target: "https://x.test/file", download: true)
        monitor.testTunnel(download)
        monitor.testTunnel(download)
        monitor.testTunnel(TunnelProbe(routeID: "r", tunnelID: "w", target: "https://x.test/", download: false))
        XCTAssertEqual(monitor.testingDelayTags.count, 8)
        XCTAssertEqual(monitor.testingTunnels.count, 2)
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(monitor.runningDelayTags.count, 4)
        XCTAssertEqual(monitor.runningTunnels, [download.key])
        for _ in 0..<100 where monitor.isTestingDelay || !monitor.testingTunnels.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(monitor.memberDelays.count, 8)
        XCTAssertEqual(monitor.tunnelResults[download.key]?.compact, "4.0 Mbps")
        XCTAssertEqual(monitor.tunnelResults["w:connect"]?.compact, "33 ms")
        monitor.testTunnel(download)
        monitor.resetUnavailableState()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(monitor.tunnelResults.isEmpty)
        XCTAssertTrue(monitor.testingTunnels.isEmpty)
    }

    func testDNSNavigationOwnsBootstrapCacheProfilesAndStaticHosts() {
        let model = AppModel()
        for (destination, tab) in [("dns", DNSSubTab.flow), ("dns_profiles", .profiles), ("dns_cache", .bootstrap), ("dns_hosts", .hosts)] {
            model.navigateToDestination(destination)
            XCTAssertEqual(model.selectedPage, .dns)
            XCTAssertEqual(model.navigation.dnsSubTab, tab)
        }
        for (kind, field, tab) in [("bootstrap", "server", DNSSubTab.bootstrap),
                                   ("dns_profile", "server", .profiles), ("steer", "dns_cache_capacity", .bootstrap)] {
            model.focusValidationIssue(.init(code: "INVALID", objectType: kind, objectID: "test", option: field, message: ""))
            XCTAssertEqual(model.selectedPage, .dns)
            XCTAssertEqual(model.navigation.dnsSubTab, tab)
        }
        model.focusValidationIssue(.init(code: "INVALID", objectType: "steer", objectID: nil, option: "log_level", message: ""))
        XCTAssertEqual(model.selectedPage, .core)
        XCTAssertEqual(model.navigation.coreSubTab, .general)
        XCTAssertEqual(SettingsSubTab.allCases.map(\.rawValue), ["自动启停", "IP 标注", "系统组件"])
        XCTAssertEqual(CoreSubTab.allCases.map(\.rawValue), ["常规", "本地代理", "配置详情"])
        model.navigateToDestination("proxies")
        XCTAssertEqual(model.selectedPage, .core)
        XCTAssertEqual(model.navigation.coreSubTab, .proxies)
        model.rawJSON = #"{"subscriptions":[{"id":"s","name":"Source","url":"https://sub.test/private","dns_hosts":{"server.test":["10.1.2.3","fd01::2"]}}]}"#
        let rows = DNSHostMappingsView(model: model).entries
        XCTAssertEqual(rows.map(\.domain), ["server.test"])
        XCTAssertEqual(rows.first?.addresses, "10.1.2.3、fd01::2")
        XCTAssertEqual(rows.first?.owner, "Source")
    }

    func testCombinedSidebarDefaultsToConnectionsAndOverviewLinksOpenSpecificTabs() {
        let model = AppModel()
        let navigation = model.navigation
        XCTAssertEqual(DNSSubTab.allCases, [.flow, .profiles, .bootstrap, .hosts])
        XCTAssertEqual(DiagnosticsSubTab.allCases, [.connections, .domain, .network])
        model.navigateToDestination("dns_hosts")
        navigation.selectSidebarPage(.diagnostics)
        XCTAssertEqual(navigation.selectedPage, .diagnostics)
        XCTAssertEqual(navigation.diagnosticsSubTab, .connections)
        navigation.selectSidebarPage(.overview)
        model.navigateToDestination("diagnostics")
        XCTAssertEqual(navigation.selectedPage, .diagnostics)
        XCTAssertEqual(navigation.diagnosticsSubTab, .network)
        navigation.selectSidebarPage(.diagnostics)
        XCTAssertEqual(navigation.diagnosticsSubTab, .network)
        model.navigateToDestination("connections")
        XCTAssertEqual(navigation.selectedPage, .diagnostics)
        XCTAssertEqual(navigation.diagnosticsSubTab, .connections)
        navigation.selectSidebarPage(.dns)
        XCTAssertEqual(navigation.dnsSubTab, .flow)
        navigation.selectSidebarPage(.diagnostics)
        XCTAssertEqual(navigation.diagnosticsSubTab, .connections)
        XCTAssertNil(navigation.domainPrefill)
    }

    func testConnectionOpensDomainTabWithPrefillAndLeavesDNSSelectionAlone() {
        let model = AppModel()
        model.navigateToDestination("dns_cache")
        model.navigateToDestination("diagnostics")
        model.navigateToDestination("connections")
        var input = DomainInput()
        input.text = "api.campus.test"
        input.network = "udp"
        input.port = "853"
        model.openDomainDiagnosis(input)
        XCTAssertEqual(model.selectedPage, .diagnostics)
        XCTAssertEqual(model.navigation.diagnosticsSubTab, .domain)
        XCTAssertEqual(model.navigation.domainPrefill, input)
        XCTAssertEqual(model.navigation.dnsSubTab, .bootstrap)
        let first = model.navigation.domainLaunchID
        XCTAssertNotNil(first)
        model.navigation.diagnosticsSubTab = .connections
        input.text = "second.test"
        input.port = "443"
        input.network = "tcp"
        model.openDomainDiagnosis(input)
        XCTAssertEqual(model.navigation.domainPrefill, input)
        XCTAssertNotEqual(first, model.navigation.domainLaunchID)
        XCTAssertFalse(input.querySystem)
        let second = model.navigation.domainLaunchID
        model.openDomainDiagnosis(input)
        XCTAssertNotEqual(second, model.navigation.domainLaunchID)
        model.navigateToDestination("connections")
        model.navigation.selectSidebarPage(.diagnostics)
        XCTAssertNil(model.navigation.domainPrefill)
    }

    func testUnifiedNavigationKeepsEditorsReachable() {
        let model = AppModel()
        XCTAssertEqual(model.rulesSubTab, .flow)
        XCTAssertEqual(AppPage.allCases, [.overview, .subscriptions, .rules, .dns, .core, .diagnostics, .settings])
        for (destination, tab) in [("rules", RulesSubTab.rules), ("routes", .routes), ("wireguard", .wireguard),
                                   ("nodes", .nodes), ("rule_sets", .ruleSets), ("flow", .flow)] {
            model.navigateToDestination(destination)
            XCTAssertEqual(model.selectedPage, .rules)
            XCTAssertEqual(model.rulesSubTab, tab)
        }
    }

    func testExpandedConditionsShowAllMatchValuesOnly() {
        let fields = RoutingGraph.conditions([
            "domain_match": .array([.string("a.test"), .string("b.test"), .string("c.test")]),
            "port": .array([.number(443)]), "name": .string("not a match"), "route": .string("hidden")
        ])
        XCTAssertEqual(fields, ["域名  a.test、b.test、c.test", "端口  443"])
    }

    func testConnectionLinksOnlyIdentifyConfirmedDestinations() {
        let flow = graph(#"""
        {"routes":[{"id":"d","kind":"direct"},{"id":"w","kind":"wireguard"},
                   {"id":"mix","kind":"selector","members":["d","w"]}],
         "rules":[{"id":"a","route":"mix"},{"id":"b","route":"d"},{"id":"c","default":true,"route":"mix"}]}
        """#)
        let d = "steer-route-d", mix = "steer-route-mix"
        XCTAssertEqual(flow.connectionFocus(rule: "final", payload: "", chains: [d, mix]), .rule(flow.steps[2].id))
        XCTAssertEqual(flow.connectionFocus(rule: "", payload: "", chains: [mix]), .group(mix))
        XCTAssertEqual(flow.connectionFocus(rule: "x", payload: "=> route(steer-route-mix)", chains: [d,mix]), .group(mix))
        XCTAssertNil(flow.connectionFocus(rule: "", payload: "", chains: [d,mix]))
        XCTAssertNil(flow.connectionFocus(rule: "final", payload: "", chains: ["steer-route-unknown"]))
    }

    func testSharedGroupAndDefaultKeepRuleOrder() throws {
        let flow = graph(#"""
        {"routes":[{"id":"d","kind":"direct"},{"id":"w","kind":"wireguard","name":"办公室"},
            {"id":"p","kind":"single","node":"s"},{"id":"mix","name":"任意组","kind":"selector","members":["d","w","p"]},
            {"id":"deny","kind":"block"}],
         "nodes":[{"id":"s","name":"节点"}],
         "rules":[{"id":"final","default":true,"route":"mix"},{"id":"first","name":"第一","route":"mix","domain_match":["site.test"]},
            {"id":"ignored","enabled":false,"route":"mix"},{"id":"second","name":"第二","route":"deny"}]}
        """#)
        XCTAssertEqual(flow.steps.map(\.title), ["第一","第二","其他流量"])
        XCTAssertEqual(flow.steps[0].summary, "域名 1")
        XCTAssertEqual(flow.inactiveCount, 1)
        XCTAssertEqual(flow.groups.count, 2)
        let group = try XCTUnwrap(flow.groups.first)
        XCTAssertEqual(group.ruleIDs, [flow.steps[0].id, flow.steps[2].id])
        XCTAssertEqual(group.defaultTag, "steer-route-d")
        XCTAssertEqual(group.nodeIDs, ["s"])
        XCTAssertEqual(group.probeTags, ["steer-route-d","steer-route-w","steer-route-p"])
        XCTAssertEqual(flow.groups.last?.probeTags, [])
        XCTAssertEqual(flow.resolved(.rule("removed")), .rule(flow.steps[0].id))
        XCTAssertEqual(flow.resolved(.group(group.id)), .group(group.id))
    }

    func testTransportSpecificRulesAndFixedUDP() {
        let flow = graph(#"""
        {"nodes":[{"id":"a"},{"id":"b"},{"id":"c"}],
         "routes":[{"id":"r","kind":"single","nodes":["a","b"],"udp_node":"c","selection":"auto"}],
         "rules":[{"id":"t","route":"r","network":["tcp"]},{"id":"u","route":"r","network":["udp"]},
                  {"id":"any","route":"r","default":true}]}
        """#)
        XCTAssertEqual(flow.steps.map(\.groups), [["steer-route-r"], ["steer-route-r-udp"], ["steer-route-r","steer-route-r-udp"]])
        XCTAssertEqual(flow.groups[0].defaultTag, "steer-route-r-auto")
        XCTAssertEqual(flow.groups[0].nodeIDs, ["a", "b"])
        XCTAssertEqual(flow.groups[0].probeTags, ["steer-route-r-node-a", "steer-route-r-node-b"])
        XCTAssertEqual(flow.groups[1].nodeIDs, ["c"])
        XCTAssertEqual(flow.groups[1].probeTags, ["steer-route-r-udp"])
        XCTAssertNil(flow.groups[1].selector)
    }

    func testPoolUnderMixedSelectorPreservesNodeIDsAndSelectedChoice() {
        let flow = graph(#"""
        {"nodes":[{"id":"a","name":"同名"},{"id":"b","name":"同名"},{"id":"c"},{"id":"d"},{"id":"last-node-id"}],
         "routes":[{"id":"d","kind":"direct"},{"id":"pool-node-id","kind":"single","nodes":["a","b","c","d","last-node-id"]},
                   {"id":"mix","kind":"selector","members":["d","pool-node-id"]}],
         "rules":[{"id":"r","route":"mix","default":true}]}
        """#)
        let mix = flow.groups[0], pool = flow.groups[1]
        XCTAssertTrue(mix.nodeIDs.isEmpty)
        XCTAssertEqual(mix.choices.last?.child, pool.id)
        XCTAssertEqual(pool.nodeIDs, ["a","b","c","d","last-node-id"])
        XCTAssertEqual(pool.probeTags.count, 5)
        let selected = "steer-route-pool-node-id-node-last-node-id"
        XCTAssertTrue(pool.visibleChoices(expanded: false, selected: selected).contains { $0.id == selected })
        XCTAssertEqual(pool.visibleChoices(expanded: true, selected: selected).count, 6)
        XCTAssertFalse(pool.probeTags.contains(pool.id + "-auto"))
    }

    func testMissingRoutesAndInactiveMembersDoNotEnableProbes() {
        let flow = graph(#"""
        {"nodes":[{"id":"a","enabled":false},{"id":"b"}],
         "routes":[{"id":"p","kind":"single","nodes":["a","b"]}],
         "rules":[{"id":"one","route":"p"},{"id":"two","route":"unknown"}]}
        """#)
        XCTAssertEqual(flow.groups.count, 2)
        XCTAssertTrue(flow.groups.allSatisfy { !$0.enabled && $0.probeTags.isEmpty && $0.nodeIDs.isEmpty })
    }

    func testDelayFailureReplacesOldResultAndNeverSelects() async throws {
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available: true, proxies: ["bad": .init(delayMS: 20)]) },
            closeConnection: { _ in XCTFail("closed a connection") },
            selectProxy: { _, _ in XCTFail("changed a selector") },
            testDelay: { group, tag in
                XCTAssertNil(group)
                if tag == "bad" { throw BackendClientError.invalidResponse }
                return ["good": 61, "other": 2]
            }))
        monitor.available = true
        monitor.memberDelays["bad"] = 20
        monitor.testRouteDelays(groups: [], targets: ["bad", "good", "good"])
        XCTAssertEqual(monitor.testingDelayTags, ["bad","good"])
        for _ in 0..<100 where monitor.isTestingDelay { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(monitor.isTestingDelay)
        XCTAssertTrue(monitor.testingDelayTags.isEmpty)
        XCTAssertEqual(monitor.failedDelayTags, ["bad"])
        XCTAssertNil(monitor.delayMS(for: "bad"))
        XCTAssertNil(monitor.delayMS(for: "other"))
        XCTAssertEqual(monitor.delayMS(for: "good"), 61)
    }

    func testDisconnectDropsLateResults() async throws {
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available: false) }, closeConnection: { _ in },
            selectProxy: { _, _ in XCTFail() },
            testDelay: { _, _ in
                try await Task.sleep(nanoseconds: 15_000_000)
                return ["p": 11]
            }))
        monitor.available = true
        monitor.testRouteDelays(groups: [], targets: ["p"])
        monitor.resetUnavailableState()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertNil(monitor.delayMS(for: "p"))
        XCTAssertFalse(monitor.isTestingDelay)
        XCTAssertTrue(monitor.testingDelayTags.isEmpty)
    }
}

@MainActor
final class OverviewPinTests: XCTestCase {
    private func sample() -> AppModel {
        let model = AppModel()
        model.rawJSON = #"""
        {"nodes":[{"id":"a","name":"A"},{"id":"b","name":"B"}],
         "routes":[{"id":"d","kind":"direct"},{"id":"w","kind":"wireguard","name":"WG","tunnel":"t"},
                   {"id":"p","kind":"single","name":"代理","nodes":["a","b"],"udp_nodes":["b","a"]},
                   {"id":"group","name":"校园网","kind":"selector","source_subscription":"one","members":["d","w"]}],
         "rules":[{"id":"r","route":"group","domain_match":["one.test"]},
                  {"id":"q","route":"group","domain_match":["two.test"]},
                  {"id":"s","route":"d","domain_match":["local.test"]},
                  {"id":"f","default":true,"route":"p"}]}
        """#
        return model
    }

    func testPinSurvivesReorderAndNameChangeButNotSourceReplacement() throws {
        let suite = "steer-test-" + UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        let model = sample()
        let raw = model.rawJSON
        let groups = model.routingGraph.groups
        let campus = try XCTUnwrap(groups.first(where: { $0.title == "校园网" }))
        let primary = try XCTUnwrap(groups.first(where: { $0.id == "steer-route-p" }))
        let udp = try XCTUnwrap(groups.first(where: { $0.id == "steer-route-p-udp" }))
        let direct = try XCTUnwrap(groups.first(where: { $0.id == "steer-route-d" }))
        let pins = OverviewPins(defaults: db)
        pins.toggle(direct)
        XCTAssertTrue(pins.items.isEmpty)
        for group in [campus, primary, udp] { pins.toggle(group) }
        pins.move(udp.pinKey, by: -1)
        XCTAssertEqual(pins.items.map(\.id), [campus.pinKey, udp.pinKey, primary.pinKey])
        XCTAssertEqual(OverviewPins(defaults: db).items, pins.items)
        XCTAssertEqual(model.rawJSON, raw)
        XCTAssertFalse(model.isDirty)
        model.rawJSON = raw.replacingOccurrences(of: "校园网", with: "校园 A")
        let updated = try XCTUnwrap(model.routingGraph.groups.first(where: { $0.title == "校园 A" }))
        XCTAssertTrue(pins.contains(updated.pinKey))
        model.rawJSON = raw.replacingOccurrences(of: #""one""#, with: #""another""#)
        let replacement = try XCTUnwrap(model.routingGraph.groups.first(where: { $0.title == "校园网" }))
        XCTAssertFalse(pins.contains(replacement.pinKey))
        pins.toggle(campus)
        pins.remove(udp.pinKey)
        XCTAssertEqual(OverviewPins(defaults: db).items.map(\.id), [primary.pinKey])
    }

    func testPinnedGroupNeedsCurrentRuntimeAndCleanMatchingConfig() throws {
        let model = sample()
        let group = try XCTUnwrap(model.routingGraph.groups.first(where: { $0.title == "校园网" }))
        let tags = group.choices.map(\.id)
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available:false) }, closeConnection: { _ in XCTFail() },
            selectProxy: { _,_ in XCTFail("No switch expected") }))
        XCTAssertEqual(group.displayedChoice(model, monitor), tags[0])
        XCTAssertFalse(group.canSwitch(model, monitor))
        group.choose(tags[1], model: model, monitor: monitor)
        model.runtime.healthy = true
        XCTAssertNil(group.displayedChoice(model, monitor))
        monitor.available = true
        monitor.proxies[group.id] = .init(type:"Selector", now:tags[0], all:tags.reversed())
        XCTAssertFalse(group.canSwitch(model, monitor))
        monitor.proxies[group.id] = .init(type:"Selector", now:tags[0], all:tags)
        XCTAssertTrue(group.canSwitch(model, monitor))
        model.isDirty = true
        XCTAssertNil(group.displayedChoice(model, monitor))
        group.choose(tags[1], model:model, monitor:monitor)
        model.isDirty = false
        model.rawJSON = model.rawJSON.replacingOccurrences(of: #""one""#, with: #""another""#)
        group.choose(tags[1], model:model, monitor:monitor)
        XCTAssertTrue(monitor.pendingSelections.isEmpty)
    }

    func testPinnedSelectionWaitsForRuntimeAndDoesNotMutateDraft() async throws {
        let model = sample()
        let raw = model.rawJSON
        model.runtime.healthy = true
        let group = try XCTUnwrap(model.routingGraph.groups.first(where: { $0.title == "校园网" }))
        let tags = group.choices.map(\.id)
        let id = group.id
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { TelemetrySnapshot(available: true, proxies:[id:.init(type:"Selector",now:tags[1],all:tags)]) },
            closeConnection: { _ in XCTFail() },
            selectProxy: { key,tag in XCTAssertEqual(key,id); XCTAssertEqual(tag,tags[1]) }))
        monitor.available = true
        monitor.proxies[id] = .init(type:"Selector", now:tags[0], all:tags)
        group.choose(tags[1], model:model, monitor:monitor)
        XCTAssertFalse(group.canSwitch(model,monitor))
        XCTAssertEqual(group.displayedChoice(model,monitor), tags[0])
        for _ in 0..<100 where !monitor.pendingSelections.isEmpty {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(group.displayedChoice(model,monitor), tags[1])
        XCTAssertTrue(group.canSwitch(model,monitor))
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.rawJSON,raw)
    }
}

extension RoutingFlowTests {
    func testDNSDefaultsToBusinessRoute() {
        let model = AppModel()
        model.rawJSON = #"{"routes":[{"id":"d","kind":"direct"},{"id":"p","kind":"single"}],"dns_profiles":[{"id":"resolver","protocol":"udp","server":"192.0.2.2"}]}"#
        let key = DNSPathKey(profile: "resolver", route: "p")
        let group = DNSGroupDraft(key: key, exit: model.dnsDefaultOutlet(key.profile))
        XCTAssertEqual(group.outlet, "p")
    }

    func testDNSOverlayEditingKeepsSubscriptionAndOtherPaths() throws {
        let model = AppModel()
        model.rawJSON = #"""
        {"main":{"dns_cache_capacity":4096},"routes":[{"id":"d","kind":"direct"},{"id":"p","kind":"single","node":"n"},{"id":"b","kind":"block"}],
         "dns_profiles":[{"id":"p1","protocol":"udp","server":"192.0.2.2","server_port":53,"query_route":"p","source_subscription":"s"}],
         "rules":[{"id":"1","route":"d","dns_profile":"p1"},{"id":"2","route":"d","dns_profile":"p1"},{"id":"3","route":"p","dns_profile":"p1"},{"id":"4","route":"b","dns_profile":"p1"}]}
        """#
        let original = model.draftItemObject(for: "dns_profiles", at: 0)
        let direct = DNSPathKey(profile: "p1", route: "d")
        let proxy = DNSPathKey(profile: "p1", route: "p")
        XCTAssertEqual(model.dnsPathKeys, [direct, proxy])
        XCTAssertEqual(model.dnsDefaultOutlet("p1"), "p")
        var draft = DNSGroupDraft(key: direct)
        draft.members.append("p2")
        XCTAssertEqual(draft.activeMembers, ["p1"])
        draft.strategy = "fallback"
        draft.cache = "off"
        draft.timeout = 500
        draft.ttl = 120
        draft.family = "ipv4"
        draft.exit = "p"
        draft.node = "n"
        model.updateDNSGroup(direct, value: draft)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.dnsLocalGroups, [draft])
        XCTAssertEqual(model.dnsLocalGroups.first?.activeMembers, ["p1","p2"])
        model.updateDNSGroup(proxy, value: DNSGroupDraft(key: proxy))
        draft.remove("p1")
        XCTAssertEqual(draft.strategy, "manual")
        model.updateDNSGroup(direct, value: draft)
        XCTAssertEqual(model.dnsLocalGroups, [draft, DNSGroupDraft(key: proxy)])
        model.updateDNSGroup(direct, value: nil)
        XCTAssertEqual(model.dnsLocalGroups, [DNSGroupDraft(key: proxy)])
        model.updateDNSGroup(proxy, value: nil)
        XCTAssertNil(model.draftValue(in: "main", key: "dns_groups"))
        XCTAssertEqual(model.draftValue(in: "main", key: "dns_cache_capacity")?.numberValue, 4096)
        XCTAssertEqual(model.draftItemObject(for: "dns_profiles", at: 0), original)
    }

    func testDNSFlowProjectsOrderedRulesAndIsolatesExcerpt() throws {
        let dns = try JSONDecoder().decode([String: JSONValue].self, from: Data(#"""
        {"rules":[
            {"action":"predefined","domain":["a.test"],"query_type":["A"],"answer":["a.test. 60 IN A 192.0.2.1"]},
            {"action":"predefined","domain":["a.test"],"query_type":["AAAA"]},
            {"action":"evaluate","domain":["b.test","c.test"],"server":"steer-dns-p-via-d-pool-123-0","tag":"g2-0"},
            {"action":"evaluate","domain":["b.test","c.test"],"server":"steer-dns-p-via-d-pool-123-1","tag":"g2-1"},
            {"action":"respond","race":true,"match_response":"g2-0"},
            {"action":"respond","race":true,"match_response":"g2-1"},
            {"action":"predefined","domain":["b.test","c.test"],"rcode":"SERVFAIL"},
            {"action":"route","server":"steer-dns-local-dhcp","domain_suffix":["local"]}],
         "servers":[{"tag":"steer-dns-p-via-d-pool-123-0","server":"192.0.2.10"},{"tag":"steer-dns-p-via-d-pool-123-1","server":"192.0.2.11"},{"tag":"steer-dns-p-via-x","server":"192.0.2.12"}],
         "final":"steer-dns-p-via-x"}
        """#.utf8))
        let keys = [DNSPathKey(profile: "p", route: "d"), DNSPathKey(profile: "p", route: "x")]
        let steps = DNSFlowStep.steps(dns: dns, keys: keys)
        XCTAssertEqual(steps.map(\.position), ["#1–2", "#3–7", "#8", "默认"])
        XCTAssertEqual(steps.map(\.category), ["hosts", "group", "local", "group"])
        XCTAssertEqual(steps.map(\.isKernelGenerated), [false, false, true, false])
        XCTAssertEqual(steps.compactMap(\.key), keys)
        XCTAssertEqual(steps[1].domains, ["b.test","c.test"])
        let excerpt = steps[1].excerpt(dns)
        XCTAssertTrue(excerpt.contains("192.0.2.10") && excerpt.contains("192.0.2.11"))
        XCTAssertFalse(excerpt.contains("192.0.2.12") || excerpt.contains("a.test"))
        XCTAssertTrue(steps[3].excerpt(dns).contains("192.0.2.12"))
    }
}
