// SPDX-License-Identifier: GPL-3.0-or-later

import Network
import SwiftUI

struct IPRegionResult: Decodable, Sendable {
    struct Codes: Codable, Sendable {
        let country, registered: String
    }
    let regions: [String: Codes]
    let geoVersion, registryDate: String

    enum CodingKeys: String, CodingKey {
        case regions
        case geoVersion = "geo_version"
        case registryDate = "registry_date"
    }
}

struct IPRegion: Equatable, Sendable {
    static func literal(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= 45 else { return nil }
        if text.contains(":") { return IPv6Address(text) == nil ? nil : text }
        guard text.contains("."), let address = IPv4Address(text),
              address.rawValue.map(String.init).joined(separator: ".") == text else { return nil }
        return text
    }

    struct Place: Equatable, Sendable {
        let code, flag, name: String
        var title: String { "\(flag) \(name)" }

        private static let places: [String: Place] = {
            let chinese = Locale(identifier: "zh-Hans")
            var result = [String: Place]()
            for region in Locale.Region.isoRegions {
                let code = region.identifier
                guard code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }),
                      !["ZZ", "EU", "AP", "UN"].contains(code),
                      let name = chinese.localizedString(forRegionCode: code) else { continue }
                let flag = code.utf8.map { String(UnicodeScalar(0x1F1E6 + Int($0) - 65)!) }.joined()
                result[code] = Place(code: code, flag: flag, name: name)
            }
            return result
        }()

        static func find(_ code: String) -> Place? { places[code.uppercased()] }
    }

    let location: Place
    let registration: Place?

    init?(_ codes: IPRegionResult.Codes) {
        guard let location = Place.find(codes.country) else { return nil }
        self.location = location
        registration = Place.find(codes.registered)
    }

    // A missing registration is neither proof of a mismatch nor proof of a native IP.
    var isBroadcast: Bool { registration.map { $0.code != location.code } ?? false }
    var marker: String { location.flag + (isBroadcast ? " 广播 IP" : "") }
    var summary: String {
        "使用地（估算）\(location.title)　注册地 \(registration?.title ?? "未知")" +
            (isBroadcast ? "　广播 IP" : "")
    }

    func matches(_ text: String) -> Bool {
        summary.localizedCaseInsensitiveContains(text) ||
            location.code.caseInsensitiveCompare(text) == .orderedSame ||
            registration?.code.caseInsensitiveCompare(text) == .orderedSame ||
            (isBroadcast && text.lowercased() == "广播ip")
    }
}

extension LiveConnectionItem {
    // A domain alone is never a reason to issue an extra DNS query.
    var regionIP: String {
        if !destinationIP.isEmpty { return destinationIP }
        return IPRegion.literal(host) ?? ""
    }
}

// One shared preference. Keep only the results for the IPs in each visible view.
// The core reads the local files on its asynchronous queue, even when disconnected.
struct IPRegionDisplay: DynamicProperty {
    @AppStorage("showIPRegionFlags") var enabled = false
    @AppStorage("resolveNodeRegions") var resolveNodeRegions = false
    @AppStorage("ipDatabaseRevision") private var revision = ""
    struct LookupKey: Equatable {
        let addresses: Set<String>
        let revision: String
        let enabled: Bool
    }

    func revisionKey(_ addresses: Set<String>) -> LookupKey {
        LookupKey(addresses: addresses, revision: revision, enabled: enabled)
    }

    @State private var values: [String: IPRegion] = [:]
    @State private var dataSource = ""
    @State private var unavailable = false

    subscript(_ address: String) -> IPRegion? { enabled ? values[address] : nil }

    @MainActor func load(_ addresses: Set<String>) async {
        guard !Task.isCancelled else { return }
        guard enabled, !addresses.isEmpty else {
            values = [:]
            unavailable = false
            return
        }
        var next = [String: IPRegion]()
        var source = ""
        var pending = addresses[...]
        do {
            while !pending.isEmpty {
                try Task.checkCancellation()
                let batch = Array(pending.prefix(4096))
                pending = pending.dropFirst(batch.count)
                let response = try await NEBackendClient().ipRegions(batch)
                try Task.checkCancellation()
                if !response.geoVersion.isEmpty {
                    source = "GeoIP \(response.geoVersion) · NRO \(response.registryDate)"
                }
                next.merge(response.regions.compactMapValues(IPRegion.init)) { _, value in value }
            }
            values = next
            dataSource = source
            unavailable = false
        } catch {
            guard !Task.isCancelled else { return }
            values = [:]
            unavailable = true
        }
    }

    var toggle: some View {
        Toggle("IP 旗帜", isOn: $enabled)
            .toggleStyle(.checkbox)
            .fixedSize()
            .help("显示 IP 估算使用地。节点库会通过引导 DNS 解析节点域名，地区信息在本机查询并缓存。")
    }

    @ViewBuilder var warning: some View {
        if enabled && unavailable {
            Text("无法读取本机 GeoIP 规则，暂时无法显示地区。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder func badge(_ address: String) -> some View {
        if let info = self[address] {
            HStack(spacing: 4) {
                Text(info.location.flag)
                if info.isBroadcast {
                    Text("广播 IP").font(.caption2.weight(.medium))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .fixedSize()
            .help(address + "\n" + info.summary + "\n" + dataSource)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(info.summary)
        }
    }

    func label(_ address: String) -> String {
        guard let info = self[address] else { return address }
        return info.marker + " " + address
    }

    func help(_ addresses: [String]) -> String {
        addresses.compactMap { ip in self[ip].map { ip + " · " + $0.summary } }.joined(separator: "\n")
    }
}
