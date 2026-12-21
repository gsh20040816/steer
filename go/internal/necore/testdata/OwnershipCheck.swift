// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// Compiled with the actual app lookup code by TestMixedConnectionOwner.
@main struct OwnershipCheck {
    static func main() throws {
        if CommandLine.arguments[1] == "client" {
            // A real nested application helper, with no system proxy changes.
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard socket >= 0 else { exit(1) }
            defer { Darwin.close(socket) }
            var proxy = sockaddr_in()
            proxy.sin_family = sa_family_t(AF_INET)
            proxy.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            proxy.sin_port = UInt16(19987).bigEndian
            proxy.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &proxy) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { exit(2) }
            let url = CommandLine.arguments[2]
            let request = "GET \(url)/ HTTP/1.1\r\nHost: \(url.dropFirst(7))\r\nConnection: close\r\n\r\n"
            let stream = FileHandle(fileDescriptor: socket)
            try stream.write(contentsOf: Data(request.utf8))
            _ = try stream.read(upToCount: 1)
            return
        }

        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        guard let c = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let ip = c["source_ip"] as? String, let port = c["source_port"] as? String,
              let listener = c["listener_port"] as? UInt16, let inbound = c["type"] as? String,
              let network = c["network"] as? String else { exit(7) }
        let item = LiveConnectionItem(id: "test", host: "", destinationIP: "", destinationPort: "",
                                      sourceIP: ip, network: network, rule: "", rulePayload: "",
                                      chains: [], download: 0, upload: 0, start: "", sourcePort: port,
                                      inbound: inbound, listenerPort: listener)
        guard let query = ConnectionOwners.Query(item), let o = ConnectionOwners.lookup([query])[query] else { exit(8) }
        guard o.pid == Int32(CommandLine.arguments[1]) else { exit(9) }
        if CommandLine.arguments[2] == "helper" {
            guard o.application == "Example Browser", o.process == "Network Worker" else { exit(10) }
        } else {
            guard o.application == nil, o.process == "curl" else { exit(11) }
        }
    }
}
