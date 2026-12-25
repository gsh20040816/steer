// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SteerApp

final class SelectorAutoTests: XCTestCase {
    func testSelectorAutoDraftRoundTripRulesAndScript() throws {
        let rulesDraft = SelectorAutoDraft(
            route: "home",
            mode: "rules",
            defaultAuto: true,
            fallback: "wg_home",
            intervalSeconds: 45,
            failThreshold: 3,
            rules: [
                SelectorAutoRuleDraft(
                    name: "家庭路由器 DNS",
                    target: "direct",
                    probes: [
                        SelectorAutoProbeDraft(kind: "dns", server: "192.168.1.1", port: "53", domain: "router.home.arpa", qtype: "A", expectIPs: "192.168.1.100", timeoutMS: "800"),
                        SelectorAutoProbeDraft(kind: "dns", server: "192.168.1.1", domain: "probe.home.arpa", qtype: "TXT", expectText: "home lan token, backup-token"),
                        SelectorAutoProbeDraft(kind: "subnet", cidrs: "192.168.1.0/24", negate: false),
                    ]
                )
            ]
        )
        let decoded = try XCTUnwrap(SelectorAutoDraft(rulesDraft.json))
        XCTAssertEqual(decoded.route, "home")
        XCTAssertEqual(decoded.mode, "rules")
        XCTAssertTrue(decoded.defaultAuto)
        XCTAssertEqual(decoded.fallback, "wg_home")
        XCTAssertEqual(decoded.intervalSeconds, 45)
        XCTAssertEqual(decoded.failThreshold, 3)
        XCTAssertEqual(decoded.rules.count, 1)
        XCTAssertEqual(decoded.rules[0].probes.count, 3)
        XCTAssertEqual(decoded.rules[0].probes[0].server, "192.168.1.1")
        XCTAssertEqual(decoded.rules[0].probes[0].expectIPs, "192.168.1.100")
        XCTAssertEqual(decoded.rules[0].probes[1].qtype, "TXT")
        XCTAssertEqual(decoded.rules[0].probes[1].expectText, "home lan token, backup-token")
        let txtJSON = rulesDraft.rules[0].probes[1].json.objectValue?["expect_text"]?.arrayValue?.compactMap(\.stringValue)
        XCTAssertEqual(txtJSON, ["home lan token", "backup-token"])
        XCTAssertEqual(decoded.rules[0].probes[2].cidrs, "192.168.1.0/24")

        let scriptDraft = SelectorAutoDraft(
            route: "campus",
            mode: "script",
            defaultAuto: false,
            fallback: "wg_campus",
            script: "def select(ctx):\n    return \"direct\"\n"
        )
        let decodedScript = try XCTUnwrap(SelectorAutoDraft(scriptDraft.json))
        XCTAssertEqual(decodedScript.mode, "script")
        XCTAssertFalse(decodedScript.defaultAuto)
        XCTAssertEqual(decodedScript.script, "def select(ctx):\n    return \"direct\"\n")
    }

    func testTelemetrySnapshotDecodesSmartSwitches() throws {
        let json = """
        {
          "available": true,
          "download_total": 100,
          "upload_total": 50,
          "connections": [],
          "proxies": {
            "steer-route-home": {
              "name": "steer-route-home",
              "type": "Selector",
              "now": "steer-route-home-smart",
              "all": ["steer-route-direct", "steer-route-wg_home", "steer-route-home-smart"]
            },
            "steer-route-home-smart": {
              "name": "steer-route-home-smart",
              "type": "Selector",
              "now": "steer-route-direct",
              "all": ["steer-route-direct", "steer-route-wg_home"]
            }
          },
          "smart_switches": {
            "home": {
              "route_id": "home",
              "group_tag": "steer-route-home",
              "auto_tag": "steer-route-home-smart",
              "active": true,
              "mode": "rules",
              "target": "direct",
              "target_tag": "steer-route-direct",
              "matched_rule": "家庭路由器 DNS",
              "detail": "DNS router.home.arpa → 192.168.1.100 (2ms)",
              "last_trigger": "network-change",
              "latency_ms": 2
            },
            "home#standby": {
              "route_id": "home",
              "policy_id": "standby",
              "group_tag": "steer-route-home",
              "auto_tag": "steer-route-home-smart-standby",
              "active": false,
              "mode": "rules",
              "target": "wg_home",
              "target_tag": "steer-route-wg_home"
            },
            "home#omitted": {
              "route_id": "home",
              "policy_id": "omitted",
              "group_tag": "steer-route-home",
              "auto_tag": "steer-route-home-smart-omitted",
              "mode": "rules",
              "target": "wg_home",
              "target_tag": "steer-route-wg_home"
            }
          }
        }
        """
        let snap = try JSONDecoder().decode(TelemetrySnapshot.self, from: Data(json.utf8))
        XCTAssertTrue(snap.available)
        let status = try XCTUnwrap(snap.smartSwitches["home"])
        XCTAssertTrue(status.active)
        XCTAssertEqual(status.target, "direct")
        XCTAssertEqual(status.matchedRule, "家庭路由器 DNS")
        XCTAssertEqual(status.lastTrigger, "network-change")
        XCTAssertEqual(snap.smartSwitches["home#standby"]?.active, false)
        XCTAssertEqual(snap.smartSwitches["home#omitted"]?.active, false)
    }

    @MainActor
    func testRoutingGraphIncludesSmartSwitchChoiceAndPreselection() throws {
        let model = AppModel()
        model.rawJSON = """
        {
          "main": {
            "id": "main",
            "schema_version": 10,
            "enabled": true,
            "log_level": "warn",
            "probe_direct": "https://direct.example/",
            "probe_proxy": "https://proxy.example/",
            "speedtest_proxy": "https://speed.example/",
            "selector_autos": [
              {
                "route": "home",
                "mode": "script",
                "default_auto": true,
                "fallback": "proxy",
                "script": "def select(ctx):\\n    return \\"direct\\"\\n"
              }
            ]
          },
          "bootstrap": { "id": "bootstrap", "protocol": "udp", "server": "1.1.1.1", "server_port": 53, "strategy": "prefer_ipv4" },
          "nodes": [
            { "id": "n1", "enabled": true, "name": "Node1", "type": "socks", "server": "198.51.100.1", "server_port": 1080 }
          ],
          "subscriptions": [],
          "routes": [
            { "id": "direct", "enabled": true, "kind": "direct" },
            { "id": "block", "enabled": true, "kind": "block" },
            { "id": "proxy", "enabled": true, "name": "Proxy", "kind": "single", "node": "n1" },
            { "id": "home", "enabled": true, "name": "家庭内网", "kind": "selector", "members": ["direct", "proxy"] }
          ],
          "dns_profiles": [
            { "id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53 }
          ],
          "local_proxies": [],
          "rules": [
            { "id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "home" }
          ]
        }
        """

        let homeObj = try XCTUnwrap(model.draftItemObject(for: "routes", at: 3))
        let editableSelector = try XCTUnwrap(model.routeSelector(in: homeObj))
        XCTAssertEqual(editableSelector.members.count, 2)
        XCTAssertNil(editableSelector.memberProblem)
        XCTAssertTrue(editableSelector.members.allSatisfy { !$0.isVirtual })
        XCTAssertTrue(editableSelector.summary.contains("智能切换"))
        XCTAssertFalse(editableSelector.summary.contains("（默认）"))

        let graph = RoutingGraph(model: model)
        let group = try XCTUnwrap(graph.groups.first { $0.id == "steer-route-home" })
        XCTAssertTrue(group.smartSwitchEligible)
        XCTAssertEqual(group.defaultTag, "steer-route-home-smart")
        let smartChoice = try XCTUnwrap(group.choices.first { $0.id == "steer-route-home-smart" })
        XCTAssertTrue(smartChoice.smartSwitch)
        XCTAssertFalse(smartChoice.automatic)
        XCTAssertEqual(smartChoice.title, "智能切换")
        XCTAssertEqual(smartChoice.targetKind, "smart")

        let nextExit = try XCTUnwrap(group.nextExit(for: "steer-route-home-smart"))
        XCTAssertEqual(nextExit.kind, "smart")
        XCTAssertEqual(nextExit.target, "steer-route-home-smart")
    }

    @MainActor
    func testMultiNodeProxyPoolSupportsBothURLTestAndSmartSwitch() throws {
        let model = AppModel()
        model.rawJSON = """
        {
          "main": {
            "id": "main",
            "schema_version": 10,
            "enabled": true,
            "log_level": "warn",
            "probe_direct": "https://direct.example/",
            "probe_proxy": "https://proxy.example/",
            "speedtest_proxy": "https://speed.example/",
            "selector_autos": [
              {
                "route": "proxy",
                "mode": "script",
                "default_auto": true,
                "fallback": "@auto",
                "script": "def select(ctx):\\n    return \\"n1\\"\\n"
              },
              {
                "route": "proxy",
                "udp": true,
                "mode": "rules",
                "default_auto": false,
                "fallback": "@auto",
                "rules": [
                  {
                    "name": "Campus",
                    "target": "n2",
                    "probes": [{ "kind": "subnet", "cidrs": ["10.0.0.0/8"] }]
                  }
                ]
              }
            ]
          },
          "bootstrap": { "id": "bootstrap", "protocol": "udp", "server": "1.1.1.1", "server_port": 53, "strategy": "prefer_ipv4" },
          "nodes": [
            { "id": "n1", "enabled": true, "name": "Node1", "type": "socks", "server": "198.51.100.1", "server_port": 1080 },
            { "id": "n2", "enabled": true, "name": "Node2", "type": "socks", "server": "198.51.100.2", "server_port": 1080 }
          ],
          "subscriptions": [],
          "routes": [
            { "id": "direct", "enabled": true, "kind": "direct" },
            { "id": "block", "enabled": true, "kind": "block" },
            { "id": "proxy", "enabled": true, "name": "Proxy", "kind": "single", "nodes": ["n1", "n2"], "udp_nodes": ["n1", "n2"] }
          ],
          "dns_profiles": [
            { "id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53 }
          ],
          "local_proxies": [],
          "rules": [
            { "id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "proxy" }
          ]
        }
        """

        let choices = model.selectorMemberChoices(for: "proxy", udp: false)
        XCTAssertEqual(choices.map(\.id), ["n1", "n2", "@auto"])

        let graph = RoutingGraph(model: model)
        let primary = try XCTUnwrap(graph.groups.first { $0.id == "steer-route-proxy" })
        XCTAssertTrue(primary.smartSwitchEligible)
        XCTAssertEqual(primary.defaultTag, "steer-route-proxy-smart")
        XCTAssertTrue(primary.choices.contains { $0.id == "steer-route-proxy-auto" && $0.automatic && $0.title == "自动选优" })
        XCTAssertTrue(primary.choices.contains { $0.id == "steer-route-proxy-smart" && $0.smartSwitch && $0.title == "智能切换" })
        XCTAssertFalse(primary.probeTags.contains("steer-route-proxy-smart"))
        XCTAssertFalse(primary.probeTags.contains("steer-route-proxy-auto"))

        let smartExit = try XCTUnwrap(primary.nextExit(for: "steer-route-proxy-smart"))
        XCTAssertEqual(smartExit.kind, "smart")
        let urltestExit = try XCTUnwrap(primary.nextExit(for: "steer-route-proxy-auto"))
        XCTAssertEqual(urltestExit.kind, "auto")

        let udp = try XCTUnwrap(graph.groups.first { $0.id == "steer-route-proxy-udp" })
        XCTAssertTrue(udp.smartSwitchEligible)
        XCTAssertTrue(udp.choices.contains { $0.id == "steer-route-proxy-udp-smart" && $0.smartSwitch })
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-proxy-smart"), "智能切换")
        XCTAssertEqual(model.displayName(forCompilerTag: "steer-route-proxy-udp-smart"), "智能切换 (UDP)")
    }

    @MainActor
    func testDeletingPolicySubscriptionPrunesManagedSelectorAuto() throws {
        let model = AppModel()
        model.rawJSON = """
        {
          "main": {
            "id": "main",
            "schema_version": 10,
            "enabled": true,
            "log_level": "warn",
            "probe_direct": "https://direct.example/",
            "probe_proxy": "https://proxy.example/",
            "speedtest_proxy": "https://speed.example/",
            "selector_autos": [
              {
                "route": "sub_campus",
                "mode": "rules",
                "default_auto": true,
                "fallback": "sub_wg",
                "rules": [
                  {
                    "name": "Campus",
                    "target": "direct",
                    "probes": [{ "kind": "subnet", "cidrs": ["10.99.0.0/16"] }]
                  }
                ]
              }
            ]
          },
          "bootstrap": { "id": "bootstrap", "protocol": "udp", "server": "1.1.1.1", "server_port": 53, "strategy": "prefer_ipv4" },
          "nodes": [],
          "subscriptions": [
            { "id": "sub1", "enabled": true, "name": "PolicySub", "url": "https://sub.example/full.json", "mode": "policy" }
          ],
          "routes": [
            { "id": "direct", "enabled": true, "kind": "direct" },
            { "id": "block", "enabled": true, "kind": "block" },
            { "id": "sub_wg", "enabled": true, "name": "WG", "kind": "wireguard", "tunnel": "wg1", "source_subscription": "sub1" },
            { "id": "sub_campus", "enabled": true, "name": "校园网", "kind": "selector", "members": ["direct", "sub_wg"], "source_subscription": "sub1" }
          ],
          "dns_profiles": [
            { "id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53 }
          ],
          "local_proxies": [],
          "rules": [
            { "id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "sub_campus", "source_subscription": "sub1" }
          ]
        }
        """

        XCTAssertEqual(model.selectorAutos.count, 1)
        model.removeDraftItem(from: "subscriptions", at: 0)
        XCTAssertTrue(model.selectorAutos.isEmpty)
    }

    @MainActor
    func testMultipleNamedStrategiesAndResolvedArrowTargets() throws {
        let model = AppModel()
        model.rawJSON = """
        {
          "main": {
            "id": "main",
            "schema_version": 10,
            "enabled": true,
            "log_level": "warn",
            "probe_direct": "https://direct.example/",
            "probe_proxy": "https://proxy.example/",
            "speedtest_proxy": "https://speed.example/",
            "selector_autos": [
              {
                "id": "campus",
                "name": "校园 DNS",
                "route": "proxy",
                "mode": "rules",
                "default_auto": true,
                "fallback": "@auto",
                "rules": [
                  {
                    "name": "校园 DNS 可达",
                    "target": "n1",
                    "probes": [{ "kind": "dns", "server": "10.0.0.53", "domain": "intranet.campus.example" }]
                  }
                ]
              },
              {
                "id": "script_alt",
                "name": "自定义脚本",
                "route": "proxy",
                "mode": "script",
                "default_auto": false,
                "fallback": "n2",
                "script": "def select(ctx):\\n    return \\"n2\\"\\n"
              }
            ]
          },
          "bootstrap": { "id": "bootstrap", "protocol": "udp", "server": "1.1.1.1", "server_port": 53, "strategy": "prefer_ipv4" },
          "nodes": [
            { "id": "n1", "enabled": true, "name": "Node1", "type": "socks", "server": "198.51.100.1", "server_port": 1080 },
            { "id": "n2", "enabled": true, "name": "Node2", "type": "socks", "server": "198.51.100.2", "server_port": 1080 }
          ],
          "subscriptions": [],
          "routes": [
            { "id": "direct", "enabled": true, "kind": "direct" },
            { "id": "block", "enabled": true, "kind": "block" },
            { "id": "proxy", "enabled": true, "name": "Proxy", "kind": "single", "nodes": ["n1", "n2"] }
          ],
          "dns_profiles": [
            { "id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53 }
          ],
          "local_proxies": [],
          "rules": [
            { "id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "proxy" }
          ]
        }
        """

        let graph = RoutingGraph(model: model)
        let proxy = try XCTUnwrap(graph.groups.first { $0.id == "steer-route-proxy" })
        // Strategy column lists: 固定选择, 自动选优, 智能 · 校园 DNS, 智能 · 自定义脚本
        XCTAssertEqual(proxy.strategies.map(\.id), [
            "fixed",
            "steer-route-proxy-auto",
            "steer-route-proxy-smart-campus",
            "steer-route-proxy-smart-script_alt",
        ])
        XCTAssertEqual(proxy.strategies.map(\.title), ["固定选择", "自动选优", "智能 · 校园 DNS", "智能 · 自定义脚本"])
        // Concrete right column excludes virtual strategies.
        XCTAssertEqual(proxy.concreteChoices.map(\.id), ["steer-route-proxy-node-n1", "steer-route-proxy-node-n2"])
        XCTAssertEqual(proxy.defaultTag, "steer-route-proxy-smart-campus")
        XCTAssertEqual(proxy.activeStrategyID(selected: "steer-route-proxy-smart-campus"), "steer-route-proxy-smart-campus")
        XCTAssertEqual(proxy.activeStrategyID(selected: "steer-route-proxy-node-n1"), "fixed")

        // Arrow resolution: smart policy delegating to @auto resolves 2 hops to the live concrete node!
        let monitor = TelemetryMonitor()
        monitor.proxies = [
            "steer-route-proxy": TelemetryProxyInfo(name: "steer-route-proxy", type: "Selector", now: "steer-route-proxy-smart-campus", all: []),
            "steer-route-proxy-smart-campus": TelemetryProxyInfo(name: "steer-route-proxy-smart-campus", type: "Selector", now: "steer-route-proxy-auto", all: []),
            "steer-route-proxy-auto": TelemetryProxyInfo(name: "steer-route-proxy-auto", type: "URLTest", now: "steer-route-proxy-node-n2", all: []),
        ]
        XCTAssertEqual(
            proxy.resolvedConcreteID(selected: "steer-route-proxy-smart-campus", model: model, monitor: monitor, live: true),
            "steer-route-proxy-node-n2"
        )
        // Offline smart policy with concrete fallback resolves to fallback node.
        XCTAssertEqual(
            proxy.resolvedConcreteID(selected: "steer-route-proxy-smart-script_alt", model: model, monitor: monitor, live: false),
            "steer-route-proxy-node-n2"
        )
        // Offline preselection supports named multi-policy tag.
        let pre = try XCTUnwrap(proxy.nextExit(for: "steer-route-proxy-smart-script_alt"))
        XCTAssertEqual(pre.kind, "smart")
        XCTAssertEqual(pre.target, "steer-route-proxy-smart-script_alt")

        // Setting second policy as default clears first policy's defaultAuto.
        model.setDefaultSelectorAuto(routeID: "proxy", udp: false, policyID: "script_alt")
        XCTAssertEqual(model.selectorAuto(for: "proxy", udp: false, policyID: "campus")?.defaultAuto, false)
        XCTAssertEqual(model.selectorAuto(for: "proxy", udp: false, policyID: "script_alt")?.defaultAuto, true)

        // Campus DNS default script checks target DNS directly without relying on 192.168.1.1.
        let campusScript = SelectorAutoDraft.defaultCampusDNSScript(primary: "direct", fallback: "wg_campus")
        XCTAssertTrue(campusScript.contains("ctx.dns("))
        XCTAssertFalse(campusScript.contains("192.168.1.1"))
    }

    @MainActor
    func testDuplicatePolicyIDsDoNotCrashAndNilSelectionDoesNotHighlightFixed() throws {
        let model = AppModel()
        model.rawJSON = """
        {
          "main": {
            "id": "main",
            "schema_version": 10,
            "enabled": true,
            "log_level": "warn",
            "probe_direct": "https://direct.example/",
            "probe_proxy": "https://proxy.example/",
            "speedtest_proxy": "https://speed.example/",
            "selector_autos": [
              {
                "id": "dup",
                "name": "策略 A",
                "route": "proxy",
                "mode": "script",
                "fallback": "n1",
                "script": "def select(ctx):\\n    return \\"n1\\"\\n"
              },
              {
                "id": "dup",
                "name": "策略 B",
                "route": "proxy",
                "mode": "script",
                "fallback": "n2",
                "script": "def select(ctx):\\n    return \\"n2\\"\\n"
              }
            ]
          },
          "bootstrap": { "id": "bootstrap", "protocol": "udp", "server": "1.1.1.1", "server_port": 53, "strategy": "prefer_ipv4" },
          "nodes": [
            { "id": "n1", "enabled": true, "name": "Node1", "type": "socks", "server": "198.51.100.1", "server_port": 1080 },
            { "id": "n2", "enabled": true, "name": "Node2", "type": "socks", "server": "198.51.100.2", "server_port": 1080 }
          ],
          "subscriptions": [],
          "routes": [
            { "id": "direct", "enabled": true, "kind": "direct" },
            { "id": "block", "enabled": true, "kind": "block" },
            { "id": "proxy", "enabled": true, "name": "Proxy", "kind": "single", "nodes": ["n1", "n2"] }
          ],
          "dns_profiles": [
            { "id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53 }
          ],
          "local_proxies": [],
          "rules": [
            { "id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "proxy" }
          ]
        }
        """

        // Must never fatalError on duplicate policy IDs in an unsaved raw JSON draft.
        let graph = RoutingGraph(model: model)
        let proxy = try XCTUnwrap(graph.groups.first { $0.id == "steer-route-proxy" })
        let smartStrategies = proxy.strategies.filter {
            if case .smart = $0.kind { return true }
            return false
        }
        XCTAssertEqual(smartStrategies.count, 1)
        XCTAssertEqual(smartStrategies.first?.id, "steer-route-proxy-smart-dup")

        // When live selection is unknown (e.g. connected + unapplied draft edit), activeStrategyID must be nil, not "fixed".
        XCTAssertNil(proxy.activeStrategyID(selected: nil))
    }
}
