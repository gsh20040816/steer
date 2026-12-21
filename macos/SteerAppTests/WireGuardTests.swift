// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import SteerApp

@MainActor
final class WireGuardTests: XCTestCase {
    private func testTunnel(_ prefixes: [String]) -> [String: JSONValue] {
        [
            "id": .string("wg_test"), "enabled": .bool(true),
            "address": .array([.string("10.77.0.2/32"), .string("fd00:1::2/128")]),
            "peers": .array([.object(["allowed_ips": .array(prefixes.map(JSONValue.string))])])
        ]
    }

    func testHerdrCreatesOnlySingleHostTCP22Rules() throws {
        let tunnel = testTunnel(["10.77.0.0/24", "fd00:1::/64"])
        for (input, expected) in [
            (" 10.77.0.9 ", "10.77.0.9/32"), ("10.77.0.9/32", "10.77.0.9/32"),
            ("fd00:1::9", "fd00:1::9/128"), ("fd00:1::9/128", "fd00:1::9/128")
        ] {
            let rule = try HerdrSSHAccess.rule(source: input, tunnel: tunnel).get()
            XCTAssertEqual(rule, [
                "source_ip_cidr": .array([.string(expected)]), "network": .string("tcp"),
                "port": .number(22), "target": .string("127.0.0.1"), "target_port": .number(22)
            ])
        }
        XCTAssertNil(tunnel["access"])
    }

    func testHerdrRejectsInvalidOrLocalSourcesEvenForFullTunnel() {
        let tunnel = testTunnel(["0.0.0.0/0", "::/0"])
        for value in [
            "", "phone.local", "10.77.0.9/24", "fd00:1::9/64", "10.77.0.9/", "10.77.0.9/32/32",
            "10.77.0.9,10.77.0.8", "10.77.0.9\u{0}junk", "10.77.0.009", "1.1", "fd00:1::9%en0",
            "0.0.0.0", "127.0.0.3", "224.1.1.1", "255.255.255.255", "169.254.1.2",
            "::", "::1", "ff02::1", "fe80::2", "::ffff:10.77.0.9"
        ] {
            XCTAssertEqual(HerdrSSHAccess.rule(source: value, tunnel: tunnel), .failure(.invalid), value)
        }
        for value in ["10.77.0.2", "fd00:1:0:0::2"] {
            XCTAssertEqual(HerdrSSHAccess.rule(source: value, tunnel: tunnel), .failure(.local))
        }
    }

    func testHerdrChecksPeerAddressFamilyAndPartialPrefixes() throws {
        var tunnel = testTunnel(["10.77.0.128/25", "10.77.0.0/-1", "10.77.0.0/33"])
        XCTAssertEqual(HerdrSSHAccess.rule(source: "10.77.0.127", tunnel: tunnel), .failure(.notAllowed))
        XCTAssertEqual(HerdrSSHAccess.rule(source: "fd00:1::1", tunnel: tunnel), .failure(.notAllowed))
        _ = try HerdrSSHAccess.rule(source: "10.77.0.129", tunnel: tunnel).get()
        tunnel["peers"] = .array((tunnel["peers"]?.arrayValue ?? []) + [
            .object(["allowed_ips": .array([.string("fd00:1::8/125")])])
        ])
        _ = try HerdrSSHAccess.rule(source: "fd00:1::f", tunnel: tunnel).get()
        XCTAssertEqual(HerdrSSHAccess.rule(source: "fd00:1::10", tunnel: tunnel), .failure(.notAllowed))
    }

    func testHerdrDetectsExistingAndShadowingRules() throws {
        var tunnel = testTunnel(["0.0.0.0/0", "::/0"])
        var rule = try HerdrSSHAccess.rule(source: "fd00:1::9", tunnel: tunnel).get()
        tunnel["access"] = .array([.object(rule)])
        XCTAssertEqual(HerdrSSHAccess.rule(source: "fd00:1:0:0::9", tunnel: tunnel), .failure(.duplicate))
        rule["source_ip_cidr"] = .array([.string("10.77.0.0/24")])
        tunnel["access"] = .array([.object(rule)])
        XCTAssertEqual(HerdrSSHAccess.rule(source: "10.77.0.9", tunnel: tunnel), .failure(.duplicate))
        rule["target_port"] = .number(2222)
        tunnel["access"] = .array([.object(rule)])
        XCTAssertEqual(HerdrSSHAccess.rule(source: "10.77.0.9", tunnel: tunnel), .failure(.conflict))
        rule["network"] = .string("udp")
        tunnel["access"] = .array([.object(rule)])
        _ = try HerdrSSHAccess.rule(source: "10.77.0.9", tunnel: tunnel).get()
    }

    func testHerdrCanEditSubscriptionTunnelWithoutDetachingIt() throws {
        var tunnel = testTunnel(["10.77.0.9/32"])
        tunnel["source_subscription"] = .string("fixture")
        let model = AppModel()
        let root = JSONValue.object(["wireguard_tunnels": .array([.object(tunnel)])])
        model.rawJSON = String(decoding: try JSONEncoder().encode(root), as: UTF8.self)
        let before = try XCTUnwrap(model.draftItemObject(for: "wireguard_tunnels", at: 0))
        let rule = try HerdrSSHAccess.rule(source: "10.77.0.9", tunnel: before).get()
        tunnel["access"] = .array([.object(rule)])
        let draft = normalizedObject(tunnel, key: "wireguard_tunnels")
        XCTAssertTrue(model.replaceDraftItem(in: "wireguard_tunnels", at: 0, object: draft))
        XCTAssertEqual(model.draftItemObject(for: "wireguard_tunnels", at: 0), tunnel)
        XCTAssertTrue(model.isDirty)
    }

    func testImportIsAtomicAndCreatesReferencedRuleBeforeDefault() throws {
        let model = AppModel()
        model.rawJSON = """
        {"routes":[{"id":"direct","kind":"direct","enabled":true}],"rules":[{"id":"default","enabled":true,"default":true,"dns_profile":"dns","route":"direct"}]}
        """
        let imported = WireGuardImportResult(tunnel:.object(["enabled":.bool(true),"address":.array([.string("10.77.0.2/32")]),"private_key":.string("test-only"),"peers":.array([])]),dns:nil,warnings:nil)
        XCTAssertTrue(model.importWireGuard(imported,name:"wg_direct",createRule:true))
        let root = try JSONDecoder().decode(JSONValue.self,from:Data(model.rawJSON.utf8)).objectValue!
        let tunnel = root["wireguard_tunnels"]!.arrayValue![0].objectValue!
        let route = root["routes"]!.arrayValue![1].objectValue!
        let rules = root["rules"]!.arrayValue!
        XCTAssertTrue(tunnel["id"]?.stringValue?.hasPrefix("wg-") == true)
        XCTAssertTrue(route["id"]?.stringValue?.hasPrefix("route-") == true)
        XCTAssertFalse(route["id"]?.stringValue?.hasPrefix("wg-route-") == true)
        XCTAssertTrue(rules[0].objectValue?["id"]?.stringValue?.hasPrefix("rule-") == true)
        XCTAssertFalse(rules[0].objectValue?["id"]?.stringValue?.hasPrefix("wg-rule-") == true)
        XCTAssertEqual(route["tunnel"]?.stringValue,tunnel["id"]?.stringValue)
        XCTAssertEqual(rules[0].objectValue?["route"]?.stringValue,route["id"]?.stringValue)
        XCTAssertEqual(rules[0].objectValue?["allowed_ips"]?.boolValue,true)
        XCTAssertNil(rules[0].objectValue?["ip_match"])
        XCTAssertEqual(rules[1].objectValue?["id"]?.stringValue,"default")
        XCTAssertTrue(model.isDirty)
        XCTAssertNotNil(model.deletionBlockReason(for:"wireguard_tunnels",at:0))
    }
    func testImportWithoutDefaultDoesNotPartiallyWrite() throws {
        let model=AppModel();model.rawJSON="{}"
        let imported=WireGuardImportResult(tunnel:.object([:]),dns:nil,warnings:nil)
        XCTAssertFalse(model.importWireGuard(imported,name:"wg",createRule:true))
        XCTAssertEqual(model.rawJSON,"{}")
    }
    func testAllowedIPsHasConnectionOnlySummaryAndIsRemovedFromDefault() {
        let rule:[String:JSONValue] = ["allowed_ips":.bool(true)]
        XCTAssertEqual(SteerUISpec.ruleSummaryTokens(rule),["allowed_ips:1"])
        XCTAssertTrue(SteerUISpec.ruleDNSContinues(rule))
        let updated = RuleDraftPolicy.replacement(for:["default":.bool(true)],proposed:rule)
        XCTAssertNil(updated["allowed_ips"])
    }
}
