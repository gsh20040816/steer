// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SteerShared
import XCTest
@testable import SteerApp

final class DomainDiagnosisTests: XCTestCase {
    private func connection(host: String = "Api.Campus.test.", network: String = "tcp", port: String = "443") -> LiveConnectionItem {
        LiveConnectionItem(id: "a", host: host, destinationIP: "192.0.2.12", destinationPort: port, sourceIP: "",
                           network: network, rule: "", rulePayload: "", chains: ["leaf","group"], download: 0, upload: 0, start: "")
    }

    func testConnectionPrefillUsesOnlyValidDomains() throws {
        XCTAssertEqual(connection().forwardChain, ["group", "leaf"])
        XCTAssertNil(DomainInput(connection: connection(host: "10.0.0.1")))
        XCTAssertNil(DomainInput(connection: connection(host: "https://example.test/a?secret")))
        XCTAssertNil(DomainInput(connection: connection(host: "example..test")))
        XCTAssertNil(DomainInput(connection: connection(network: "icmp")))
        XCTAssertNil(DomainInput(connection: connection(port: "0")))
        XCTAssertNil(DomainInput(connection: connection(port: "65536")))
        let input = try XCTUnwrap(DomainInput(connection: connection(network: "UDP", port: "853")))
        XCTAssertEqual(input.network, "udp")
        XCTAssertEqual(input.portNumber, 853)
        XCTAssertFalse(input.querySystem)
    }

    func testCompareAndFilterByExactHostPortAndProtocol() throws {
        let report = DomainReport(host: "api.campus.test", loaded: true, dns: [], answers: [
            DomainAnswer(type: "system", state: "OK", addresses: ["192.0.2.9"], milliseconds: 4),
            DomainAnswer(type: "A", state: "OK", addresses: ["192.0.2.12"], milliseconds: 3),
            DomainAnswer(type: "AAAA", state: "无地址", addresses: [], milliseconds: 2)
        ], routes: [])
        let input = try XCTUnwrap(DomainInput(connection: connection()))
        XCTAssertNotNil(report.comparison)
        XCTAssertTrue(report.matches(connection(), input: input))
        XCTAssertFalse(report.matches(connection(host: "other.test"), input: input))
        XCTAssertFalse(report.matches(connection(network: "udp"), input: input))
        XCTAssertFalse(report.matches(connection(port: "80"), input: input))
        var incomplete = report
        incomplete.answers?.removeLast()
        XCTAssertNil(incomplete.comparison)
    }

    func testOfflineDryRunThroughLinkedCore() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let paths = NEStoragePaths.resolve(overrideRoot: temp)
        let client = NEBackendClient(paths: paths)
        let saved = try await client.loadConfiguration()
        let input = try XCTUnwrap(DomainInput(connection: connection()))
        let report = try await client.diagnose(input, document: saved.document)
        XCTAssertEqual(report.host, "api.campus.test")
        XCTAssertFalse(report.loaded)
        XCTAssertNil(report.answers)
        XCTAssertEqual(report.dns.count, 2)
        XCTAssertFalse(report.dns[0].resolver.isEmpty)
        XCTAssertEqual(report.routes.first?.ip, "")
        XCTAssertFalse(report.routes.first?.decision.steps?.isEmpty ?? true)
        let after = try await client.loadConfiguration()
        XCTAssertEqual(after.revision, saved.revision)
    }

    func testDecisionGroupsPreservePathAndOrigin() {
        let decision = DomainDecision(index: 7, condition: "", action: "route", server: "", resolver: "", uncertain: "",
                                      steps: [.init(tag: "campus", kind: "selector", choice: "pending")])
        let report = DomainReport(host: "campus.test", loaded: false, dns: [decision,decision], routes: [
            .init(ip: "192.0.2.1", decision: decision), .init(ip: "192.0.2.2", decision: decision)
        ])
        XCTAssertEqual(decision.path(dns: true), "dns.rules[6]")
        XCTAssertEqual(decision.path(dns: false), "route.rules[6]")
        XCTAssertEqual(decision.choice, "下次预选")
        XCTAssertEqual(report.groupedRoutes.map(\.ip), ["192.0.2.1、192.0.2.2"])
    }
}
