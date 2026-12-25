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
