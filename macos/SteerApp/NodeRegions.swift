// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation
#if canImport(SteerShared)
import SteerShared
#endif

extension IPRegion {
    // Only suppress a matching prefix in the rendered label, never in the saved name.
    func nodeTitle(_ name: String) -> String {
        guard name.hasPrefix(location.flag) else { return name }
        return name.dropFirst().trimmingCharacters(in: .whitespaces)
    }
}

/// Only node server names enter this cache, never traffic destinations or DNS upstreams.
actor NodeRegionCache {
    struct Entry: Codable, Sendable {
        let ip: String
        let codes: IPRegionResult.Codes
        let resolved: Date
        let revision: String

        var region: IPRegion? { IPRegion(codes) }
        func fresh(at now: Date) -> Bool {
            let age = now.timeIntervalSince(resolved)
            return age >= 0 && age < 6 * 3600
        }
    }

    static let shared = NodeRegionCache(file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent(SteerConstants.appBundleIdentifier + "/node-regions-v1.json"))
    private let file: URL?
    private var entries: [String: Entry] = [:]
    private var retryAfter: [String: Date] = [:]
    private var dirty = false

    init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = saved
        }
    }

    static func domain(_ raw: String?) -> String? {
        guard let raw, IPRegion.literal(raw) == nil else { return nil }
        var input = DomainInput()
        input.text = raw
        guard !input.isIP, input.validDomain else { return nil }
        return input.host.hasSuffix(".") ? String(input.host.dropLast()) : input.host
    }

    // No subscription names, URLs, credentials or cleartext hostnames on disk.
    private func key(_ host: String) -> String {
        Data(SHA256.hash(data: Data(host.utf8))).base64EncodedString()
    }

    func cached(_ hosts: Set<String>) -> [String: Entry] {
        var result = [String: Entry]()
        for host in hosts { result[host] = entries[key(host)] }
        return result
    }

    func refresh(_ host: String, revision: String, now: Date = Date(),
                 resolve: @Sendable (String) async throws -> [String] = { try await NEBackendClient().resolveNodeAddresses($0) },
                 locate: @Sendable ([String]) async throws -> [String: IPRegionResult.Codes] = {
                     try await NEBackendClient().ipRegions($0).regions
                 }) async -> Entry? {
        let id = key(host)
        let previous = entries[id]
        guard !Task.isCancelled, Self.domain(host) == host else { return nil }
        let fresh = previous?.fresh(at: now) == true
        if fresh && previous?.revision == revision { return previous }
        if let retry = retryAfter[id], retry > now { return previous }
        do {
            // A new GeoIP/NRO revision can reclassify a cached address without DNS.
            let addresses: [String]
            let resolved: Date
            if fresh, let previous {
                addresses = [previous.ip]
                resolved = previous.resolved
            } else {
                addresses = try await resolve(host)
                resolved = now
            }
            try Task.checkCancellation()
            if !addresses.isEmpty {
                let results = try await locate(addresses)
                try Task.checkCancellation()
                // The existing GeoIP bridge excludes private, fake and ambiguous IPs.
                for ip in addresses {
                    guard let codes = results[ip], IPRegion(codes) != nil else { continue }
                    let entry = Entry(ip: ip, codes: codes, resolved: resolved, revision: revision)
                    entries[id] = entry
                    retryAfter[id] = nil
                    dirty = true
                    return entry
                }
            }
        } catch {
            if Task.isCancelled { return previous }
        }
        retryAfter[id] = now.addingTimeInterval(300)
        return previous
    }

    func save() {
        retryAfter = retryAfter.filter { $0.value > Date() }
        guard dirty, let file else { return }
        if entries.count > 4096 {
            entries = Dictionary(uniqueKeysWithValues: entries.sorted { $0.value.resolved > $1.value.resolved }
                .prefix(4096).map { ($0.key, $0.value) })
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            dirty = false
        } catch {
            // Keep the in-memory results if the cache directory isn't writable.
        }
    }
}

/// Shared UI store so Node Library, Routing Flow, and Overview display consistent
/// node flags without issuing duplicate DNS or GeoIP lookups when switching tabs.
@MainActor
final class NodeRegionStore: ObservableObject {
    struct RequestKey: Equatable {
        let ips: Set<String>
        let domains: Set<String>
        let revision: String
        let enabled: Bool
        let resolveDomains: Bool
    }

    static let shared = NodeRegionStore()

    @Published private(set) var domainEntries: [String: NodeRegionCache.Entry] = [:]
    @Published private(set) var ipRegions: [String: IPRegion] = [:]
    private var loadedIPRevision = ""
    private let cache: NodeRegionCache

    init(cache: NodeRegionCache = .shared) {
        self.cache = cache
    }

    func region(serverIP: String?, nodeDomain: String?, enabled: Bool, resolveDomains: Bool) -> IPRegion? {
        guard enabled else { return nil }
        if let ip = serverIP { return ipRegions[ip] }
        if resolveDomains, let host = nodeDomain { return domainEntries[host]?.region }
        return nil
    }

    func help(serverIP: String?, nodeDomain: String?, region: IPRegion, enabled: Bool, resolveDomains: Bool) -> String {
        if enabled, resolveDomains, let host = nodeDomain, let entry = domainEntries[host] {
            return "\(host) → \(entry.ip)\n\(region.summary)\n上次解析：\(entry.resolved.formatted())"
        }
        return (serverIP ?? "") + "\n" + region.summary
    }

    func decoratedTitle(
        _ rawTitle: String,
        serverIP: String?,
        nodeDomain: String?,
        enabled: Bool,
        resolveDomains: Bool
    ) -> String {
        guard let info = region(serverIP: serverIP, nodeDomain: nodeDomain, enabled: enabled, resolveDomains: resolveDomains) else {
            return rawTitle
        }
        return "\(info.location.flag) \(info.nodeTitle(rawTitle))"
    }

    func sync(
        _ key: RequestKey,
        locate: @escaping @Sendable ([String]) async throws -> [String: IPRegionResult.Codes] = {
            try await NEBackendClient().ipRegions($0).regions
        },
        resolve: @escaping @Sendable (String) async throws -> [String] = {
            try await NEBackendClient().resolveNodeAddresses($0)
        },
        periodicRefresh: Bool = true
    ) async {
        guard key.enabled else { return }
        if !key.ips.isEmpty {
            await loadLiteralIPs(key.ips, revision: key.revision, locate: locate)
        }
        guard key.resolveDomains, !key.domains.isEmpty else { return }

        let cached = await cache.cached(key.domains)
        guard !Task.isCancelled else { return }
        for (host, entry) in cached {
            domainEntries[host] = entry
        }

        repeat {
            let now = Date()
            var pending = key.domains.filter { host in
                guard let entry = domainEntries[host] else { return true }
                return entry.revision != key.revision || !entry.fresh(at: now)
            }.makeIterator()

            let cache = self.cache
            await withTaskGroup(of: (String, NodeRegionCache.Entry?).self) { group in
                func enqueue(_ host: String) {
                    group.addTask {
                        (host, await cache.refresh(host, revision: key.revision, resolve: resolve, locate: locate))
                    }
                }
                for _ in 0..<4 {
                    if let host = pending.next() { enqueue(host) }
                }
                for await (host, entry) in group {
                    guard !Task.isCancelled else { return }
                    if let entry {
                        domainEntries[host] = entry
                    }
                    if let next = pending.next() { enqueue(next) }
                }
            }
            await cache.save()
            guard periodicRefresh else { return }
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
        } while !Task.isCancelled
    }

    private func loadLiteralIPs(
        _ addresses: Set<String>,
        revision: String,
        locate: @Sendable ([String]) async throws -> [String: IPRegionResult.Codes]
    ) async {
        if loadedIPRevision != revision {
            ipRegions = [:]
            loadedIPRevision = revision
        }
        let missing = addresses.filter { ipRegions[$0] == nil }
        guard !missing.isEmpty else { return }
        var pending = Array(missing)[...]
        do {
            while !pending.isEmpty {
                try Task.checkCancellation()
                let batch = Array(pending.prefix(4096))
                pending = pending.dropFirst(batch.count)
                let results = try await locate(batch)
                try Task.checkCancellation()
                for (ip, codes) in results {
                    if let region = IPRegion(codes) {
                        ipRegions[ip] = region
                    }
                }
            }
        } catch {
            // Keep previously resolved regions on transient errors.
        }
    }
}

extension IPRegionDisplay {
    func nodeRequest(ips: Set<String>, domains: Set<String>) -> NodeRegionStore.RequestKey {
        NodeRegionStore.RequestKey(
            ips: enabled ? ips : [],
            domains: (enabled && resolveNodeRegions) ? domains : [],
            revision: revision,
            enabled: enabled,
            resolveDomains: resolveNodeRegions
        )
    }
}
