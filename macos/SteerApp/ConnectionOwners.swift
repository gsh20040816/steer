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

// Read only while the connection inspector is visible. The view retains matches by
// connection identity and start time. Scan once for all unresolved flows. Never send process paths to the tunnel.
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
        let tables = snapshot(ports: Set(queries.map(\.port)))
        for (network, batch) in Dictionary(grouping: queries, by: \.network) {
            let table = tables[network] ?? [:]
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

    // Use the SDK's typed fields, never offsets into an XNU PCB snapshot.
    // macOS may deny access to a process; in that case leave it unattributed.
    private static func snapshot(ports: Set<UInt16>) -> [String: [UInt16: [Socket]]] {
        guard !ports.isEmpty else { return [:] }
        let count = Int(proc_listallpids(nil, 0))
        guard count > 0, count < 1 << 20 else { return [:] }
        var pids = [Int32](repeating: 0, count: count + 64)
        let used = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard used > 0, used < pids.count else { return [:] }
        var tables: [String: [UInt16: [Socket]]] = [:]
        let stride = MemoryLayout<proc_fdinfo>.stride
        let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for pid in pids.prefix(Int(used)) where pid > 0 {
            guard !Task.isCancelled else { return [:] }
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0, size < 16 << 20 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
            let length = fds.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard length > 0, Int(length) % stride == 0 else { continue }
            for fd in fds.prefix(Int(length) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
                guard !Task.isCancelled else { return [:] }
                var info = socket_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                      let (network, port, socket) = decode(info.psi, pid: pid), ports.contains(port) else { continue }
                tables[network, default: [:]][port, default: []].append(socket)
            }
        }
        return tables
    }

    static func decode(_ info: socket_info, pid: Int32) -> (String, UInt16, Socket)? {
        let tcp = info.soi_protocol == IPPROTO_TCP && info.soi_kind == SOCKINFO_TCP
        guard tcp || (info.soi_protocol == IPPROTO_UDP && info.soi_kind == SOCKINFO_IN),
              info.soi_family == AF_INET || info.soi_family == AF_INET6 else { return nil }
        let inet = tcp ? info.soi_proto.pri_tcp.tcpsi_ini : info.soi_proto.pri_in
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: inet.insi_lport))
        let remotePort = UInt16(bigEndian: UInt16(truncatingIfNeeded: inet.insi_fport))
        guard port != 0, remotePort != 0 else { return nil }
        let local: Data
        let remote: Data
        if inet.insi_vflag & UInt8(INI_IPV4) != 0 {
            local = withUnsafeBytes(of: inet.insi_laddr.ina_46.i46a_addr4) { Data($0) }
            remote = withUnsafeBytes(of: inet.insi_faddr.ina_46.i46a_addr4) { Data($0) }
        } else if inet.insi_vflag & UInt8(INI_IPV6) != 0 {
            local = withUnsafeBytes(of: inet.insi_laddr.ina_6) { Data($0) }
            remote = withUnsafeBytes(of: inet.insi_faddr.ina_6) { Data($0) }
        } else { return nil }
        return (tcp ? "TCP" : "UDP", port, Socket(local: local, remote: remote, remotePort: remotePort, pid: pid))
    }
}
