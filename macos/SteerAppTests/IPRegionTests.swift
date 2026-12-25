// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
@testable import SteerShared
import XCTest
@testable import SteerApp

final class IPRegionTests: XCTestCase {
    func testFlagUsesEstimatedLocationAndBroadcastRequiresDistinctKnownRegions() throws {
        let info = try XCTUnwrap(IPRegion(.init(country: "jp", registered: "US")))
        XCTAssertEqual(info.location.flag, "🇯🇵")
        XCTAssertEqual(info.registration?.flag, "🇺🇸")
        XCTAssertEqual(info.marker, "🇯🇵 广播 IP")
        XCTAssertEqual(info.nodeTitle("🇯🇵 Tokyo"), "Tokyo")
        XCTAssertEqual(info.nodeTitle("🇺🇸 Tokyo"), "🇺🇸 Tokyo")
        XCTAssertEqual(info.nodeTitle("Tokyo 🇯🇵"), "Tokyo 🇯🇵")
        XCTAssertTrue(info.summary.contains("估算"))
        for query in ["美国", "日本", "🇯🇵", "广播", "广播ip", "us", "JP"] {
            XCTAssertTrue(info.matches(query), query)
        }
        for registration in ["", "CN", "cn", "ZZ", "EU", "unknown"] {
            let local = try XCTUnwrap(IPRegion(.init(country: "CN", registered: registration)))
            XCTAssertFalse(local.isBroadcast)
            XCTAssertEqual(local.marker, "🇨🇳")
            XCTAssertFalse(local.matches("广播 IP"))
        }
        for code in ["", "PRIVATE", "ZZ", "EU", "00", "x?"] {
            XCTAssertNil(IPRegion(.init(country: code, registered: "JP")))
        }
    }

    func testUseConnectionTargetNeverGuessFromHostOrExit() {
        func item(_ host: String, _ ip: String) -> LiveConnectionItem {
            LiveConnectionItem(id: "a", host: host, destinationIP: ip, destinationPort: "443",
                               sourceIP: "8.8.8.8", network: "TCP", rule: "", rulePayload: "",
                               chains: ["🇯🇵 Tokyo"], download: 0, upload: 0, start: "")
        }
        XCTAssertEqual(item("site.test", "1.1.1.1").regionIP, "1.1.1.1")
        XCTAssertEqual(item("site.test", "").regionIP, "")
        XCTAssertEqual(item("8.8.8.8", "").regionIP, "8.8.8.8")
        XCTAssertEqual(item("2606:4700:4700::1111", "").regionIP, "2606:4700:4700::1111")
        XCTAssertNil(IPRegion.literal("1.1.1.1:443"))
        XCTAssertNil(IPRegion.literal("https://one.one.one.one"))
        XCTAssertNil(IPRegion.literal("1.2.3"))
        XCTAssertEqual(item("site.test", "1.1.1.1").targetDisplay, "site.test:443")
    }

    @MainActor func testServerLiteralsAreIndependentOfNamesAndDraftValues() {
        let model = AppModel()
        let document = #"{"main":{},"nodes":[{"id":"n","name":"US","server":"13.112.1.1","server_port":443},{"id":"s","server":"jp.example.test"}],"dns_profiles":[{"id":"dns","server":"2606:4700:4700::1111","server_port":53}]}"#
        model.rawJSON = document
        XCTAssertEqual(model.nodeItems.compactMap(\.serverIP), ["13.112.1.1"])
        XCTAssertEqual(model.nodeItems.compactMap(\.nodeDomain), ["jp.example.test"])
        XCTAssertEqual(model.draftItems(for: "dns_profiles").first?.serverIP, "2606:4700:4700::1111")
        XCTAssertEqual(model.rawJSON, document)
    }

    func testOnlyResolveNodeDomains() {
        XCTAssertEqual(NodeRegionCache.domain(" Edge.Example.Com. "), "edge.example.com")
        for host in ["localhost", "", "1.1.1.1", "::1", "2606:4700:4700::1111", "node.test:443",
                     "https://node.test", "bad..host", "user:secret@node.test", "not a host"] {
            XCTAssertNil(NodeRegionCache.domain(host))
        }
    }

    func testNodeFlagPersistenceAndOfflineFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("flags.json")
        let host = "edge.example.test"
        let cache = NodeRegionCache(file: file)
        let now = Date()
        let first = await cache.refresh(host, revision: "v1", now: now, resolve: { _ in
            ["198.18.0.1", "2606:4700:4700::1111", "8.8.8.8"]
        }, locate: { _ in
            ["8.8.8.8": .init(country: "US", registered: "US"),
             "2606:4700:4700::1111": .init(country: "JP", registered: "US")]
        })
        XCTAssertEqual(first?.region?.marker, "🇯🇵 广播 IP")
        await cache.save()
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(host))
        let reopened = NodeRegionCache(file: file)
        let hit = await reopened.refresh(host, revision: "v1", now: now.addingTimeInterval(60),
            resolve: { _ in XCTFail("fresh cache should skip DNS"); return [] },
            locate: { _ in XCTFail("fresh cache should skip GeoIP"); return [:] })
        XCTAssertEqual(hit?.region, first?.region)
        let updated = await reopened.refresh(host, revision: "v2", now: now.addingTimeInterval(120),
            resolve: { _ in XCTFail("database changes need no DNS"); return [] },
            locate: { ips in
                XCTAssertEqual(ips, ["2606:4700:4700::1111"])
                return [ips[0]: .init(country: "DE", registered: "DE")]
            })
        XCTAssertEqual(updated?.region?.marker, "🇩🇪")
        XCTAssertEqual(updated?.resolved, hit?.resolved)
        let later = now.addingTimeInterval(7 * 3600)
        let stale = await reopened.refresh(host, revision: "v2", now: later,
            resolve: { _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(stale?.region, updated?.region)
        let cooldown = await reopened.refresh(host, revision: "v2", now: later.addingTimeInterval(60),
            resolve: { _ in XCTFail("failed DNS should back off"); return [] })
        XCTAssertEqual(cooldown?.region, updated?.region)
        let changed = await reopened.refresh(host, revision: "v2", now: later.addingTimeInterval(301),
            resolve: { _ in ["8.8.8.8"] },
            locate: { _ in ["8.8.8.8": .init(country: "US", registered: "US")] })
        XCTAssertEqual(changed?.region?.marker, "🇺🇸")
        XCTAssertEqual(changed?.ip, "8.8.8.8")
    }

    func testUnknownAnswersAndInvalidHostHaveNoNodeFlag() async {
        let cache = NodeRegionCache(file: nil)
        let invalid = await cache.refresh("user@node.test", revision: "",
            resolve: { _ in XCTFail("refuse non-hosts"); return [] })
        XCTAssertNil(invalid)
        let unknown = await cache.refresh("node.test", revision: "",
            resolve: { _ in ["10.0.1.1", "198.18.1.1"] }, locate: { _ in [:] })
        XCTAssertNil(unknown)
    }

    @MainActor
    func testNodeRegionStoreSyncsLiteralIPsAndDomainsForRoutingFlowAndOverview() async {
        let store = NodeRegionStore(cache: NodeRegionCache(file: nil))
        let req = NodeRegionStore.RequestKey(
            ips: ["8.8.8.8"],
            domains: ["edge.example.test"],
            revision: "v1",
            enabled: true,
            resolveDomains: true
        )
        await store.sync(
            req,
            locate: { addrs in
                var out: [String: IPRegionResult.Codes] = [:]
                for ip in addrs {
                    if ip == "8.8.8.8" { out[ip] = .init(country: "US", registered: "US") }
                    if ip == "1.1.1.1" { out[ip] = .init(country: "JP", registered: "AU") }
                }
                return out
            },
            resolve: { host in host == "edge.example.test" ? ["1.1.1.1"] : [] },
            periodicRefresh: false
        )

        XCTAssertEqual(store.decoratedTitle("US Node", serverIP: "8.8.8.8", nodeDomain: nil, enabled: true, resolveDomains: false), "🇺🇸 US Node")
        XCTAssertEqual(store.decoratedTitle("JP Node", serverIP: nil, nodeDomain: "edge.example.test", enabled: true, resolveDomains: true), "🇯🇵 JP Node")
        XCTAssertEqual(store.decoratedTitle("🇯🇵 JP Node", serverIP: nil, nodeDomain: "edge.example.test", enabled: true, resolveDomains: true), "🇯🇵 JP Node")
        XCTAssertEqual(store.decoratedTitle("JP Node", serverIP: nil, nodeDomain: "edge.example.test", enabled: true, resolveDomains: false), "JP Node")
        XCTAssertEqual(store.decoratedTitle("US Node", serverIP: "8.8.8.8", nodeDomain: nil, enabled: false, resolveDomains: true), "US Node")

        let model = AppModel()
        model.rawJSON = #"""
        {
          "main": {"schema_version": 10},
          "nodes": [
            {"id": "n-ip", "enabled": true, "name": "IP Node", "type": "socks", "server": "8.8.8.8", "server_port": 1080},
            {"id": "n-dom", "enabled": true, "name": "Domain Node", "type": "socks", "server": "Edge.Example.Test.", "server_port": 1080}
          ],
          "routes": [
            {"id": "direct", "enabled": true, "kind": "direct"},
            {"id": "proxy", "enabled": true, "name": "Proxy", "kind": "single", "nodes": ["n-ip", "n-dom"]}
          ],
          "dns_profiles": [{"id": "d", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53}],
          "rules": [{"id": "def", "enabled": true, "default": true, "dns_profile": "d", "route": "proxy"}]
        }
        """#
        let choices = model.routingGraph.groups.flatMap(\.choices)
        XCTAssertEqual(choices.first(where: { $0.nodeID == "n-ip" })?.serverIP, "8.8.8.8")
        XCTAssertEqual(choices.first(where: { $0.nodeID == "n-dom" })?.nodeDomain, "edge.example.test")
    }

    func testFixedGeoAndOptionalNROHaveIndependentSchedulesAndFailureCooldown() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let schedule = DatabaseSchedule(defaults: defaults)
        let info = DatabaseInfo(version: "202612202206", updatedAt: 0, geosite: 1, geoip: 2)
        let date = try XCTUnwrap(info.published)
        let now = date.addingTimeInterval(86400 * 7)
        XCTAssertNil(info.updated)
        XCTAssertFalse(schedule.isDue(.geo, info: info, now: now.addingTimeInterval(-1)))
        XCTAssertTrue(schedule.isDue(.geo, info: info, now: now))
        XCTAssertTrue(schedule.isDue(.nro, info: info, now: now))
        defaults.set(30, forKey: DatabaseKind.nro.intervalKey)
        XCTAssertFalse(schedule.isDue(.nro, info: info, now: now))
        defaults.set(false, forKey: DatabaseSchedule.nroAutoKey)
        XCTAssertFalse(schedule.isDue(.nro, info: nil, now: now))
        XCTAssertTrue(schedule.isDue(.geo, info: nil, now: now))
        defaults.set(false, forKey: DatabaseKind.geo.automaticKey)
        XCTAssertFalse(schedule.isDue(.geo, info: nil, now: now))
        defaults.set(true, forKey: DatabaseKind.geo.automaticKey)
        XCTAssertThrowsError(try UpdateSource.url("http://example.org/data", fallback: ""))
        XCTAssertThrowsError(try UpdateSource.url("https://user:pass@example.org/data", fallback: ""))
        XCTAssertEqual(try UpdateSource.url("", fallback: "https://example.org/data").host, "example.org")
        defaults.set(now, forKey: DatabaseKind.geo.retryKey)
        XCTAssertFalse(schedule.isDue(.geo, info: nil, now: now))
        XCTAssertTrue(schedule.isDue(.geo, info: nil, now: now.addingTimeInterval(3600)))
        let updated = DatabaseInfo(version: "20261220", updatedAt: Int64(now.timeIntervalSince1970), geosite: 0, geoip: 0)
        XCTAssertFalse(schedule.isDue(.geo, info: updated, now: now.addingTimeInterval(7200)))
    }

    func testEmbeddedSeedNeverReplacesNewerDownload() {
        func manifest(_ version: String) -> Data {
            Data(#"{"upstream":{"version":"\#(version)"}}"#.utf8)
        }
        let newer = manifest("202612202206"), older = manifest("202612082203")
        XCTAssertTrue(NEStoragePaths.keepInstalledSeed(existing: newer, bundled: older))
        XCTAssertFalse(NEStoragePaths.keepInstalledSeed(existing: older, bundled: newer))
        XCTAssertFalse(NEStoragePaths.keepInstalledSeed(existing: Data(), bundled: newer))
    }

    func testLocalDatabaseStatusWithoutVPNOrConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = NEBackendClient(paths: .resolve(overrideRoot: root))
        let result = try await client.databaseStatus(.nro)
        XCTAssertEqual(result.version.count, 8)
        XCTAssertNotNil(result.published)
        XCTAssertNil(result.updated)
        do {
            _ = try await client.databaseStatus(.geo)
            XCTFail("Expected missing Geo seed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GeoSite"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testRegionBridgeIsOfflineAndMissingSeedDoesNotCreateConfig() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = NEBackendClient(paths: .resolve(overrideRoot: root))
        let result = try await client.ipRegions(["10.1.0.8", "198.18.0.1", "localhost", "::1"])
        XCTAssertTrue(result.regions.isEmpty)
        do {
            _ = try await client.ipRegions(["8.8.8.8"])
            XCTFail("Missing GeoIP data must not result in a location based on registration alone")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GeoIP"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
