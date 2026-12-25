// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import NetworkExtension
import SteerShared
import XCTest
@testable import SteerApp

final class OnDemandTests: XCTestCase {
    func testBuildsFullNativeNEOnDemandRulesWithoutArtificialLimits() throws {
        let settings = OnDemandSettings(
            enabled: true,
            keepActiveOnQuit: true,
            disconnectOnSleep: true,
            rules: [
                OnDemandRuleDraft(
                    name: "有线网保持现状",
                    action: .ignore,
                    interfaceType: .ethernet,
                    dnsServers: ["192.168.1.1", "[2001:0db8::0053]"],
                    dnsSearchDomains: ["home.arpa", "corp.example"],
                    probeURL: "http://192.168.1.1/"
                ),
                OnDemandRuleDraft(
                    name: "信任 Wi-Fi",
                    action: .disconnect,
                    interfaceType: .wiFi,
                    ssids: ["My Home, 5G", "Campus; Wi-Fi"]
                ),
                OnDemandRuleDraft(
                    enabled: false,
                    name: "已禁用的规则",
                    action: .connect,
                    interfaceType: .wiFi,
                    ssids: ["Should-Skip"]
                ),
                OnDemandRuleDraft(
                    name: "按域名按需评估",
                    action: .evaluateConnection,
                    interfaceType: .any,
                    connectionRules: [
                        EvaluateConnectionRuleDraft(
                            action: .connectIfNeeded,
                            matchDomains: ["intranet.example", "git.corp.example"],
                            useDNSServers: ["10.0.0.53"],
                            probeURL: "https://probe.intranet.example/health"
                        ),
                        EvaluateConnectionRuleDraft(
                            action: .neverConnect,
                            matchDomains: ["captive.apple.com"],
                            useDNSServers: ["not-used-when-never-connect"],
                            probeURL: "ftp://ignored"
                        ),
                    ]
                ),
                OnDemandRuleDraft(
                    name: "兜底自动启动",
                    action: .connect,
                    interfaceType: .any
                ),
            ]
        )

        XCTAssertTrue(settings.validate().isEmpty, "Unexpected validation issues: \(settings.validate())")
        let built = try settings.buildNERules()
        XCTAssertEqual(built.count, 4)

        let r0 = try XCTUnwrap(built[0] as? NEOnDemandRuleIgnore)
        XCTAssertEqual(r0.interfaceTypeMatch, .ethernet)
        XCTAssertNil(r0.ssidMatch)
        XCTAssertEqual(r0.dnsServerAddressMatch, ["192.168.1.1", "2001:db8::53"])
        XCTAssertEqual(r0.dnsSearchDomainMatch, ["home.arpa", "corp.example"])
        XCTAssertEqual(r0.probeURL?.absoluteString, "http://192.168.1.1/")

        let r1 = try XCTUnwrap(built[1] as? NEOnDemandRuleDisconnect)
        XCTAssertEqual(r1.interfaceTypeMatch, .wiFi)
        XCTAssertEqual(r1.ssidMatch, ["My Home, 5G", "Campus; Wi-Fi"])
        XCTAssertNil(r1.dnsServerAddressMatch)

        let r2 = try XCTUnwrap(built[2] as? NEOnDemandRuleEvaluateConnection)
        XCTAssertEqual(r2.interfaceTypeMatch, .any)
        XCTAssertEqual(r2.connectionRules?.count, 2)
        let eval0 = try XCTUnwrap(r2.connectionRules?.first)
        XCTAssertEqual(eval0.action, .connectIfNeeded)
        XCTAssertEqual(eval0.matchDomains, ["intranet.example", "git.corp.example"])
        XCTAssertEqual(eval0.useDNSServers, ["10.0.0.53"])
        XCTAssertEqual(eval0.probeURL?.absoluteString, "https://probe.intranet.example/health")
        let eval1 = try XCTUnwrap(r2.connectionRules?.last)
        XCTAssertEqual(eval1.action, .neverConnect)
        XCTAssertEqual(eval1.matchDomains, ["captive.apple.com"])
        XCTAssertNil(eval1.useDNSServers)
        XCTAssertNil(eval1.probeURL)

        let r3 = try XCTUnwrap(built[3] as? NEOnDemandRuleConnect)
        XCTAssertEqual(r3.interfaceTypeMatch, .any)
        XCTAssertNil(r3.ssidMatch)
    }

    func testValidationRejectsInvalidOnDemandConfigurationsAndAllowsDisabling() {
        // Enabled without any active rules.
        let empty = OnDemandSettings(enabled: true, rules: [])
        XCTAssertFalse(empty.validate().isEmpty)
        XCTAssertThrowsError(try empty.buildNERules())

        // Disabled On-Demand must NEVER be blocked by invalid stored rules.
        let disabledWithBrokenRule = OnDemandSettings(enabled: false, rules: [
            OnDemandRuleDraft(action: .disconnect, interfaceType: .ethernet, ssids: ["Home"], dnsServers: ["bad"])
        ])
        XCTAssertTrue(disabledWithBrokenRule.validate().isEmpty)

        // SSID requires .wiFi (reject both .ethernet and .any).
        let ethernetConflict = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .disconnect, interfaceType: .ethernet, ssids: ["Home"])
        ])
        XCTAssertFalse(ethernetConflict.validate().isEmpty)
        let anyConflict = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .disconnect, interfaceType: .any, ssids: ["Home"])
        ])
        XCTAssertFalse(anyConflict.validate().isEmpty)

        // SSID > 32 UTF-8 bytes rejected per IEEE 802.11.
        let longSSID = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .disconnect, interfaceType: .wiFi, ssids: [String(repeating: "a", count: 33)])
        ])
        XCTAssertFalse(longSSID.validate().isEmpty)

        // Invalid DNS server IP.
        let badDNS = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .disconnect, dnsServers: ["not-an-ip"])
        ])
        XCTAssertFalse(badDNS.validate().isEmpty)

        // Invalid search domain (URL or glob).
        let badSearch = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .disconnect, dnsSearchDomains: ["*.corp.example"])
        ])
        XCTAssertFalse(badSearch.validate().isEmpty)

        // Invalid probe URL (scheme, embedded credentials, fragment, spaces).
        for bad in ["ftp://192.168.1.1/", "https://user:pass@192.168.1.1/", "http://192.168.1.1/#frag", "http://192.168.1.1/a b"] {
            let s = OnDemandSettings(enabled: true, rules: [
                OnDemandRuleDraft(action: .disconnect, probeURL: bad)
            ])
            XCTAssertFalse(s.validate().isEmpty, "Expected probeURL \(bad) to fail validation")
        }

        // EvaluateConnection requires at least one connection rule with non-empty valid domains.
        let emptyEval = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .evaluateConnection, connectionRules: [])
        ])
        XCTAssertFalse(emptyEval.validate().isEmpty)

        let emptyDomains = OnDemandSettings(enabled: true, rules: [
            OnDemandRuleDraft(action: .evaluateConnection, connectionRules: [
                EvaluateConnectionRuleDraft(action: .connectIfNeeded, matchDomains: [])
            ])
        ])
        XCTAssertFalse(emptyDomains.validate().isEmpty)
    }

    func testPresetsAndNewlineSSIDParsingPreserveCommasAndSpaces() throws {
        XCTAssertEqual(
            OnDemandRuleDraft.parseSSIDs("My Home, 5G\nOffice; Wi-Fi\n\nMy Home, 5G\nCafe Guest"),
            ["My Home, 5G", "Office; Wi-Fi", "Cafe Guest"]
        )
        for preset in OnDemandPreset.allCases {
            let settings = OnDemandSettings(enabled: true, rules: preset.makeRules())
            XCTAssertTrue(settings.validate().isEmpty, "Preset \(preset.rawValue) failed validation: \(settings.validate())")
            let rules = try settings.buildNERules()
            XCTAssertFalse(rules.isEmpty, "Preset \(preset.rawValue) built 0 NE rules")
        }
    }

    @MainActor
    func testStorePersistencePermissionsAndQuitBehavior() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let paths = NEStoragePaths.resolve(overrideRoot: temp)
        let store = OnDemandStore(paths: paths)
        store.clearPausedFlags()

        XCTAssertFalse(store.shouldKeepActiveOnQuit)
        let configured = OnDemandSettings(
            enabled: true,
            keepActiveOnQuit: true,
            disconnectOnSleep: false,
            rules: OnDemandPreset.trustedWiFiDisconnect.makeRules()
        )
        try store.saveLocal(configured)

        // File must be mode 0600 on disk.
        let filePath = URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("on-demand-v1.json").path
        let attrs = try FileManager.default.attributesOfItem(atPath: filePath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Requires actual system On-Demand to be active before skipping disconnect on Cmd+Q.
        XCTAssertFalse(store.shouldKeepActiveOnQuit)
        store.updateSystemStatusForTesting(OnDemandSystemStatus(hasProfile: true, isOnDemandEnabled: true, ruleCount: 2))
        XCTAssertTrue(store.shouldKeepActiveOnQuit)

        // Manual disconnect pauses On-Demand, so Cmd+Q returns to normal disconnect behavior.
        store.markPausedByManualDisconnect()
        XCTAssertFalse(store.shouldKeepActiveOnQuit)
        store.clearPausedFlags()
        store.updateSystemStatusForTesting(OnDemandSystemStatus(hasProfile: true, isOnDemandEnabled: true, ruleCount: 2))
        XCTAssertTrue(store.shouldKeepActiveOnQuit)

        // App-quit pause is tracked separately from manual disconnect.
        store.markPausedByAppQuit()
        XCTAssertTrue(store.pausedByAppQuit)
        XCTAssertFalse(store.pausedByManualDisconnect)

        // Reloading from disk preserves saved settings; uninstall clears messages & data.
        let reloaded = OnDemandStore(paths: paths)
        XCTAssertEqual(reloaded.settings, configured)
        reloaded.statusMessage = "done"
        reloaded.errorMessage = "err"
        reloaded.resetForUninstall(removeUserData: true)
        XCTAssertFalse(reloaded.settings.enabled)
        XCTAssertTrue(reloaded.settings.rules.isEmpty)
        XCTAssertNil(reloaded.statusMessage)
        XCTAssertNil(reloaded.errorMessage)
    }
}
