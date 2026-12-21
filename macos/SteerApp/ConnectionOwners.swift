// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Darwin
import Network

struct LiveConnectionItem: Identifiable, Hashable {
    let id: String
    let host: String
    let destinationIP: String
    let destinationPort: String
    let sourceIP: String
    let network: String
    let rule: String
    let rulePayload: String
    let chains: [String]
    let download: UInt64
    let upload: UInt64
    let start: String

    var sourcePort: String = ""
    var inbound: String = ""
    var listenerPort: UInt16?

    // sing-box Clash API reports the last outbound first. Present the same
    // direction as the resolver and routing diagrams, from group to leaf.
    var forwardChain: [String] { Array(chains.reversed()) }

    var sourceDisplay: String {
        guard !sourceIP.isEmpty else { return "未识别" }
        guard !sourcePort.isEmpty, sourcePort != "0" else { return sourceIP }
        return sourceIP.contains(":") ? "[\(sourceIP)]:\(sourcePort)" : "\(sourceIP):\(sourcePort)"
    }

    var isRemotePeer: Bool { inbound.lowercased().hasPrefix("wireguard") }

    func matches(_ text: String, owner: ConnectionOwner?) -> Bool {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || [targetDisplay, destinationIP, sourceDisplay, owner?.label ?? "", owner?.detail ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }

    var targetDisplay: String {
        let base = host.isEmpty ? destinationIP : host
        let address = base.contains(":") && !base.hasPrefix("[") ? "[\(base)]" : base
        return destinationPort.isEmpty ? base : "\(address):\(destinationPort)"
    }
}

struct ConnectionOwner: Equatable, Sendable {
    let application: String?
    let process: String
    let pid: Int32

    init?(executable: String, pid: Int32) {
        guard pid > 0, executable.hasPrefix("/"), !executable.hasSuffix("/") else { return nil }
        let parts = executable.split(separator: "/")
        guard let name = parts.last else { return nil }
        // Helpers may be nested inside their own .app in the enclosing bundle.
        application = parts.indices.dropLast().first(where: {
            parts[$0].lowercased().hasSuffix(".app") && parts[$0].count > 4 && parts[$0 + 1] == "Contents"
        }).map { String(parts[$0].dropLast(4)) }
        process = String(name)
        self.pid = pid
    }

    var label: String { application ?? process }
    var detail: String { "\(process) · PID \(pid)" }

    static func read(_ pid: Int32) -> Self? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return Self(executable: String(cString: path), pid: pid)
    }
}

// Read only while the connection inspector is visible. One snapshot per
// protocol, independent of flow count. Never send process paths to the tunnel.
enum ConnectionOwners {
    struct Query: Hashable, Sendable {
        let id: String
        let start: String
        let network: String
        let source: Data
        let port: UInt16
        let destination: Data?
        let targetPort: UInt16?
        let proxy: Bool

        init?(_ item: LiveConnectionItem) {
            let kind = item.inbound.split(separator: "/").first?.lowercased() ?? ""
            let proxy = ["mixed", "http", "socks"].contains(kind)
            guard (kind == "tun" || proxy), ["TCP", "UDP"].contains(item.network),
                  let ip = address(item.sourceIP), !ip.allSatisfy({ $0 == 0 }),
                  let port = UInt16(item.sourcePort), port != 0, !item.id.isEmpty else { return nil }
            id = item.id
            start = item.start
            network = item.network
            source = ip
            self.port = port
            destination = address(item.destinationIP)
            targetPort = proxy ? item.listenerPort : UInt16(item.destinationPort)
            guard let targetPort, targetPort > 0 else { return nil }
            self.proxy = proxy
        }
    }

    struct Socket {
        let local: Data
        let remote: Data
        let remotePort: UInt16
        let pid: Int32
    }

    static func address(_ text: String) -> Data? {
        if let v4 = IPv4Address(text) { return v4.rawValue }
        if let v6 = IPv6Address(text) { return v6.asIPv4?.rawValue ?? v6.rawValue }
        return nil
    }

    static func matchingPID(_ q: Query, sockets: [Socket]) -> Int32? {
        var candidate: Int32?
        for s in sockets where s.local == q.source {
            if q.proxy {
                // A local HTTP/SOCKS client talks to the listener, not the
                // requested website. Ignore other flows reusing this port.
                guard s.remotePort == q.targetPort, s.remote == q.source,
                      q.source == address("127.0.0.1") || q.source == address("::1") else { continue }
            } else {
                guard s.remotePort != 0, s.remotePort == q.targetPort,
                      q.destination == nil || q.destination == s.remote else { continue }
            }
            guard s.pid > 0, candidate == nil || candidate == s.pid else { return nil }
            candidate = s.pid
        }
        return candidate
    }

    static func lookup(_ queries: [Query]) -> [Query: ConnectionOwner] {
        var result: [Query: ConnectionOwner] = [:]
        var byPID: [Int32: ConnectionOwner] = [:]
        for (network, batch) in Dictionary(grouping: queries, by: \.network) {
            let table = snapshot(network: network, ports: Set(batch.map(\.port)))
            for q in batch {
                guard !Task.isCancelled else { return [:] }
                guard let sockets = table[q.port], let pid = matchingPID(q, sockets: sockets),
                      let owner = byPID[pid] ?? ConnectionOwner.read(pid) else { continue }
                byPID[pid] = owner
                result[q] = owner
            }
        }
        return result
    }

    private static func snapshot(network: String, ports: Set<UInt16>) -> [UInt16: [Socket]] {
        let name = "net.inet.\(network.lowercased()).pcblist_n"
        var length = 0
        guard sysctlbyname(name, nil, &length, nil, 0) == 0, length >= 24, length <= 32 << 20 else { return [:] }
        var bytes = Data(count: length)
        guard bytes.withUnsafeMutableBytes({ sysctlbyname(name, $0.baseAddress, &length, nil, 0) }) == 0,
              length <= bytes.count else { return [:] }
        return bytes.withUnsafeBytes { raw in
            var table: [UInt16: [Socket]] = [:]
            func word(_ pos: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: pos, as: UInt32.self)) }
            func port(_ pos: Int) -> UInt16 { UInt16(raw[pos]) << 8 | UInt16(raw[pos+1]) }
            // XNU pcblist_n uses an xinpgen header, followed by 8-byte
            // aligned records. Validate the layouts before reading offsets.
            guard length >= 24, word(0) == 24 else { return [:] }
            var i = 24
            while i + 8 <= length {
                let size = word(i)
                guard size >= 8, i + size <= length else { return [:] }
                if size == 104, word(i+4) == 16, i + 208 <= length,
                   word(i+104) == 104, word(i+108) == 1, ports.contains(port(i+18)) {
                    // xinpcb_n followed by xsocket_n.so_last_pid
                    let flags = raw[i+44]
                    if flags & 3 != 0 {
                        let offset = flags & 1 != 0 ? 12 : 0
                        let s = Socket(local: Data(raw[(i+64+offset)..<(i+80)]),
                                       remote: Data(raw[(i+48+offset)..<(i+64)]),
                                       remotePort: port(i+16), pid: Int32(truncatingIfNeeded: word(i+104+68)))
                        table[port(i+18), default: []].append(s)
                    }
                }
                i += (size + 7) & ~7
            }
            return table
        }
    }
}
