// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

struct SmartSwitchRuntimeStatus: Decodable, Hashable, Sendable {
    let routeID: String
    let policyID: String
    let policyName: String
    let udp: Bool
    let groupTag: String
    let autoTag: String
    let active: Bool
    let mode: String
    let target: String
    let targetTag: String
    let matchedRule: String
    let detail: String
    let error: String
    let usedFallback: Bool
    let lastTrigger: String
    let lastCheckedUnix: Int64
    let latencyMS: Int

    enum CodingKeys: String, CodingKey {
        case udp, active, mode, target, detail, error
        case routeID = "route_id"
        case policyID = "policy_id"
        case policyName = "policy_name"
        case groupTag = "group_tag"
        case autoTag = "auto_tag"
        case targetTag = "target_tag"
        case matchedRule = "matched_rule"
        case usedFallback = "used_fallback"
        case lastTrigger = "last_trigger"
        case lastCheckedUnix = "last_checked_unix"
        case latencyMS = "latency_ms"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routeID = try c.decodeIfPresent(String.self, forKey: .routeID) ?? ""
        policyID = try c.decodeIfPresent(String.self, forKey: .policyID) ?? ""
        policyName = try c.decodeIfPresent(String.self, forKey: .policyName) ?? ""
        udp = try c.decodeIfPresent(Bool.self, forKey: .udp) ?? false
        groupTag = try c.decodeIfPresent(String.self, forKey: .groupTag) ?? ""
        autoTag = try c.decodeIfPresent(String.self, forKey: .autoTag) ?? ""
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        targetTag = try c.decodeIfPresent(String.self, forKey: .targetTag) ?? ""
        matchedRule = try c.decodeIfPresent(String.self, forKey: .matchedRule) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        usedFallback = try c.decodeIfPresent(Bool.self, forKey: .usedFallback) ?? false
        lastTrigger = try c.decodeIfPresent(String.self, forKey: .lastTrigger) ?? ""
        lastCheckedUnix = try c.decodeIfPresent(Int64.self, forKey: .lastCheckedUnix) ?? 0
        latencyMS = try c.decodeIfPresent(Int.self, forKey: .latencyMS) ?? 0
    }
}

struct SmartSwitchWANInfo: Decodable, Equatable, Sendable {
    let interface: String
    let ips: [String]
    let cidrs: [String]

    enum CodingKeys: String, CodingKey {
        case interface, ips, cidrs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        interface = try c.decodeIfPresent(String.self, forKey: .interface) ?? ""
        ips = try c.decodeIfPresent([String].self, forKey: .ips) ?? []
        cidrs = try c.decodeIfPresent([String].self, forKey: .cidrs) ?? []
    }
}

struct SmartSwitchProbeOutput: Decodable, Equatable, Sendable {
    let target: String
    let matchedRule: String
    let detail: String
    let error: String
    let usedFallback: Bool
    let latencyMS: Int
    let wan: SmartSwitchWANInfo?

    enum CodingKeys: String, CodingKey {
        case target, detail, error, wan
        case matchedRule = "matched_rule"
        case usedFallback = "used_fallback"
        case latencyMS = "latency_ms"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        matchedRule = try c.decodeIfPresent(String.self, forKey: .matchedRule) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        usedFallback = try c.decodeIfPresent(Bool.self, forKey: .usedFallback) ?? false
        latencyMS = try c.decodeIfPresent(Int.self, forKey: .latencyMS) ?? 0
        wan = try c.decodeIfPresent(SmartSwitchWANInfo.self, forKey: .wan)
    }
}

struct SelectorAutoProbeDraft: Identifiable, Equatable {
    let id: UUID
    var kind: String // "dns", "tcp", "http", "subnet"
    var server: String
    var port: String
    var domain: String
    var qtype: String
    var expectIPs: String
    var expectText: String
    var url: String
    var expectStatus: String
    var tlsSHA256: String
    var insecure: Bool
    var cidrs: String
    var timeoutMS: String
    var negate: Bool

    init(
        id: UUID = UUID(),
        kind: String = "dns",
        server: String = "",
        port: String = "",
        domain: String = "",
        qtype: String = "A",
        expectIPs: String = "",
        expectText: String = "",
        url: String = "",
        expectStatus: String = "",
        tlsSHA256: String = "",
        insecure: Bool = false,
        cidrs: String = "",
        timeoutMS: String = "",
        negate: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.server = server
        self.port = port
        self.domain = domain
        self.qtype = qtype
        self.expectIPs = expectIPs
        self.expectText = expectText
        self.url = url
        self.expectStatus = expectStatus
        self.tlsSHA256 = tlsSHA256
        self.insecure = insecure
        self.cidrs = cidrs
        self.timeoutMS = timeoutMS
        self.negate = negate
    }

    init?(_ json: JSONValue) {
        guard let obj = json.objectValue, let kind = obj["kind"]?.stringValue, !kind.isEmpty else { return nil }
        self.id = UUID()
        self.kind = kind
        self.server = obj["server"]?.stringValue ?? ""
        self.port = obj["port"]?.numberValue.flatMap { Int(exactly: $0) }.map { $0 > 0 ? String($0) : "" } ?? ""
        self.domain = obj["domain"]?.stringValue ?? ""
        self.qtype = obj["qtype"]?.stringValue ?? "A"
        self.expectIPs = (obj["expect_ips"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", ")
        self.expectText = (obj["expect_text"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", ")
        self.url = obj["url"]?.stringValue ?? ""
        self.expectStatus = (obj["expect_status"]?.arrayValue ?? []).compactMap { $0.numberValue.flatMap { Int(exactly: $0) }.map(String.init) }.joined(separator: ", ")
        self.tlsSHA256 = obj["tls_sha256"]?.stringValue ?? ""
        self.insecure = obj["insecure"]?.boolValue ?? false
        self.cidrs = (obj["cidrs"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", ")
        self.timeoutMS = obj["timeout_ms"]?.numberValue.flatMap { Int(exactly: $0) }.map { $0 > 0 ? String($0) : "" } ?? ""
        self.negate = obj["negate"]?.boolValue ?? false
    }

    var json: JSONValue {
        var obj: [String: JSONValue] = ["kind": .string(kind)]
        if let ms = Int(timeoutMS.trimmingCharacters(in: .whitespacesAndNewlines)), ms > 0 {
            obj["timeout_ms"] = .number(Double(ms))
        }
        if negate { obj["negate"] = .bool(true) }
        switch kind {
        case "dns":
            let srv = server.trimmingCharacters(in: .whitespacesAndNewlines)
            if !srv.isEmpty { obj["server"] = .string(srv) }
            if let p = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), p > 0 {
                obj["port"] = .number(Double(p))
            }
            let dom = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            if !dom.isEmpty { obj["domain"] = .string(dom) }
            let qt = qtype.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !qt.isEmpty && qt != "A" { obj["qtype"] = .string(qt) }
            if qt == "TXT" {
                let texts = Self.splitLinesOrCommas(expectText)
                if !texts.isEmpty { obj["expect_text"] = .array(texts.map(JSONValue.string)) }
            } else {
                let ips = Self.splitTokens(expectIPs)
                if !ips.isEmpty { obj["expect_ips"] = .array(ips.map(JSONValue.string)) }
            }
        case "tcp":
            let srv = server.trimmingCharacters(in: .whitespacesAndNewlines)
            if !srv.isEmpty { obj["server"] = .string(srv) }
            if let p = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), p > 0 {
                obj["port"] = .number(Double(p))
            }
        case "http":
            let target = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty { obj["url"] = .string(target) }
            let statuses = Self.splitTokens(expectStatus).compactMap(Int.init)
            if !statuses.isEmpty { obj["expect_status"] = .array(statuses.map { .number(Double($0)) }) }
            let fp = tlsSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fp.isEmpty { obj["tls_sha256"] = .string(fp) }
            if insecure { obj["insecure"] = .bool(true) }
        case "subnet":
            let list = Self.splitTokens(cidrs)
            if !list.isEmpty { obj["cidrs"] = .array(list.map(JSONValue.string)) }
        default:
            break
        }
        return .object(obj)
    }

    static func splitTokens(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" || $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func splitLinesOrCommas(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct SelectorAutoRuleDraft: Identifiable, Equatable {
    let id: UUID
    var name: String
    var target: String
    var probes: [SelectorAutoProbeDraft]

    init(id: UUID = UUID(), name: String = "", target: String, probes: [SelectorAutoProbeDraft] = [SelectorAutoProbeDraft()]) {
        self.id = id
        self.name = name
        self.target = target
        self.probes = probes
    }

    init?(_ json: JSONValue) {
        guard let obj = json.objectValue, let target = obj["target"]?.stringValue else { return nil }
        self.id = UUID()
        self.name = obj["name"]?.stringValue ?? ""
        self.target = target
        self.probes = (obj["probes"]?.arrayValue ?? []).compactMap(SelectorAutoProbeDraft.init)
    }

    var json: JSONValue {
        var obj: [String: JSONValue] = [
            "target": .string(target),
            "probes": .array(probes.map(\.json)),
        ]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { obj["name"] = .string(trimmed) }
        return .object(obj)
    }
}

struct SelectorAutoDraft: Equatable {
    static let urltestTarget = "@auto"
    static let maxPerGroup = 8

    static func statusKey(route: String, udp: Bool) -> String {
        udp ? "\(route):udp" : route
    }

    static func policyKey(route: String, udp: Bool, policyID: String) -> String {
        let base = statusKey(route: route, udp: udp)
        return policyID.isEmpty ? base : "\(base)#\(policyID)"
    }

    static func compiledTag(route: String, udp: Bool, policyID: String) -> String {
        let base = "steer-route-\(route)\(udp ? "-udp" : "")-smart"
        return policyID.isEmpty ? base : "\(base)-\(policyID)"
    }

    var id: String
    var name: String
    var route: String
    var udp: Bool
    var mode: String // "rules" or "script"
    var defaultAuto: Bool
    var fallback: String
    var intervalSeconds: Int
    var failThreshold: Int
    var rules: [SelectorAutoRuleDraft]
    var script: String

    var statusKey: String { Self.statusKey(route: route, udp: udp) }
    var policyKey: String { Self.policyKey(route: route, udp: udp, policyID: id) }
    var compiledTag: String { Self.compiledTag(route: route, udp: udp, policyID: id) }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if !id.isEmpty { return id }
        return "智能切换"
    }

    var strategyLabel: String {
        let title = displayName
        return title == "智能切换" ? title : "智能 · \(title)"
    }

    init(
        id: String = "",
        name: String = "",
        route: String,
        udp: Bool = false,
        mode: String = "rules",
        defaultAuto: Bool = true,
        fallback: String = "",
        intervalSeconds: Int = 30,
        failThreshold: Int = 2,
        rules: [SelectorAutoRuleDraft] = [],
        script: String = ""
    ) {
        self.id = id
        self.name = name
        self.route = route
        self.udp = udp
        self.mode = mode
        self.defaultAuto = defaultAuto
        self.fallback = fallback
        self.intervalSeconds = intervalSeconds
        self.failThreshold = failThreshold
        self.rules = rules
        self.script = script
    }

    init?(_ json: JSONValue) {
        guard let obj = json.objectValue, let route = obj["route"]?.stringValue, !route.isEmpty else { return nil }
        self.id = obj["id"]?.stringValue ?? ""
        self.name = obj["name"]?.stringValue ?? ""
        self.route = route
        self.udp = obj["udp"]?.boolValue ?? false
        self.mode = obj["mode"]?.stringValue ?? "rules"
        self.defaultAuto = obj["default_auto"]?.boolValue ?? false
        self.fallback = obj["fallback"]?.stringValue ?? ""
        self.intervalSeconds = obj["interval_seconds"]?.numberValue.flatMap { Int(exactly: $0) } ?? 30
        self.failThreshold = obj["fail_threshold"]?.numberValue.flatMap { Int(exactly: $0) } ?? 2
        self.rules = (obj["rules"]?.arrayValue ?? []).compactMap(SelectorAutoRuleDraft.init)
        self.script = obj["script"]?.stringValue ?? ""
    }

    var json: JSONValue {
        var obj: [String: JSONValue] = [
            "route": .string(route),
            "mode": .string(mode),
            "fallback": .string(fallback),
        ]
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty { obj["id"] = .string(trimmedID) }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { obj["name"] = .string(trimmedName) }
        if udp { obj["udp"] = .bool(true) }
        if defaultAuto { obj["default_auto"] = .bool(true) }
        if intervalSeconds > 0 && intervalSeconds != 30 {
            obj["interval_seconds"] = .number(Double(intervalSeconds))
        }
        if failThreshold > 0 && failThreshold != 2 {
            obj["fail_threshold"] = .number(Double(failThreshold))
        }
        if mode == "script" {
            obj["script"] = .string(script)
        } else {
            obj["rules"] = .array(rules.map(\.json))
        }
        return .object(obj)
    }

    static func defaultCampusDNSScript(primary: String, fallback: String) -> String {
        """
        def select(ctx):
            # 经物理网卡直连探测指定 DNS 服务器是否可达（不依赖路由器网关或网段）
            res = ctx.dns("10.0.0.53:53", "intranet.campus.example", timeout_ms=800)
            if res.ok:
                print("目标 DNS 可达，使用直连")
                return "\(primary)"
            return "\(fallback)"
        """
    }

    static func defaultScript(primary: String, fallback: String) -> String {
        """
        def select(ctx):
            # 经物理网卡直连探测路由器专属 TXT 记录（避免 192.168.1.1 泛解析劫持误判）
            res = ctx.dns("192.168.1.1:53", "probe.home.arpa", qtype="TXT")
            if res.ok and "home-lan-token" in res.answers:
                print("命中家庭路由器 TXT 标识")
                return "\(primary)"
            return "\(fallback)"
        """
    }

    static func defaultPoolScript(primary: String, fallback: String) -> String {
        """
        def select(ctx):
            # 示例：目标内网 DNS 可达时切指定 TCP 稳定节点，否则交回「自动选优」(@auto)
            res = ctx.dns("10.0.0.53:53", "intranet.campus.example", timeout_ms=800)
            if res.ok:
                print("目标 DNS 可达，切到指定节点")
                return "\(primary)"
            return "\(fallback)"
        """
    }
}

extension AppModel {
    var selectorAutos: [SelectorAutoDraft] {
        (draftValue(in: "main", key: "selector_autos")?.arrayValue ?? []).compactMap(SelectorAutoDraft.init)
    }

    func selectorAutos(for routeID: String, udp: Bool = false) -> [SelectorAutoDraft] {
        selectorAutos.filter { $0.route == routeID && $0.udp == udp }
    }

    func selectorAuto(for routeID: String, udp: Bool = false) -> SelectorAutoDraft? {
        selectorAutos(for: routeID, udp: udp).first
    }

    func selectorAuto(for routeID: String, udp: Bool = false, policyID: String) -> SelectorAutoDraft? {
        selectorAutos.first { $0.route == routeID && $0.udp == udp && $0.id == policyID }
    }

    func nextSmartPolicyID(for routeID: String, udp: Bool = false) -> String {
        let existingIDs = Set(selectorAutos(for: routeID, udp: udp).map(\.id))
        let existingRoutes = Set(draftItems(for: "routes").map(\.identifier))
        let suffixPrefix = udp ? "\(routeID)-udp-smart-" : "\(routeID)-smart-"
        for index in 1...99 {
            let candidate = "s\(index)"
            if !existingIDs.contains(candidate) && !existingRoutes.contains(suffixPrefix + candidate) {
                return candidate
            }
        }
        return "s\(existingIDs.count + 1)"
    }

    func upsertSelectorAuto(_ value: SelectorAutoDraft, replacingPolicyID: String? = nil) {
        var list = selectorAutos
        let matchID = replacingPolicyID ?? value.id
        let pos = list.firstIndex { $0.route == value.route && $0.udp == value.udp && $0.id == matchID } ?? list.count
        list.removeAll { $0.route == value.route && $0.udp == value.udp && ($0.id == matchID || $0.id == value.id) }
        if value.defaultAuto {
            for idx in list.indices where list[idx].route == value.route && list[idx].udp == value.udp {
                list[idx].defaultAuto = false
            }
        }
        list.insert(value, at: min(pos, list.count))
        let encoded = list.map(\.json)
        setDraftValue(in: "main", key: "selector_autos", value: encoded.isEmpty ? nil : .array(encoded))
    }

    func removeSelectorAuto(routeID: String, udp: Bool = false, policyID: String) {
        var list = selectorAutos
        list.removeAll { $0.route == routeID && $0.udp == udp && $0.id == policyID }
        let encoded = list.map(\.json)
        setDraftValue(in: "main", key: "selector_autos", value: encoded.isEmpty ? nil : .array(encoded))
    }

    func setDefaultSelectorAuto(routeID: String, udp: Bool = false, policyID: String?) {
        var list = selectorAutos
        for idx in list.indices where list[idx].route == routeID && list[idx].udp == udp {
            list[idx].defaultAuto = (policyID != nil && list[idx].id == policyID)
        }
        let encoded = list.map(\.json)
        setDraftValue(in: "main", key: "selector_autos", value: encoded.isEmpty ? nil : .array(encoded))
    }

    func updateSelectorAuto(_ routeID: String, udp: Bool = false, value: SelectorAutoDraft?) {
        if let value {
            guard value.route == routeID && value.udp == udp else { return }
            upsertSelectorAuto(value, replacingPolicyID: value.id)
        } else {
            var list = selectorAutos
            list.removeAll { $0.route == routeID && $0.udp == udp }
            let encoded = list.map(\.json)
            setDraftValue(in: "main", key: "selector_autos", value: encoded.isEmpty ? nil : .array(encoded))
        }
    }

    func selectorSmartSwitchIsNodePool(routeID: String) -> Bool {
        let routes = draftItems(for: "routes")
        guard let item = routes.first(where: { $0.identifier == routeID }) else { return false }
        return item.kind == "single"
    }

    func selectorMemberChoices(for routeID: String, udp: Bool = false) -> [(id: String, label: String)] {
        let routes = draftItems(for: "routes")
        guard let item = routes.first(where: { $0.identifier == routeID }),
              let obj = draftItemObject(for: "routes", at: item.index) else { return [] }
        switch obj["kind"]?.stringValue {
        case "selector":
            guard !udp else { return [] }
            let memberIDs = (obj["members"]?.arrayValue ?? []).compactMap(\.stringValue)
            return memberIDs.compactMap { memberID in
                guard let child = routes.first(where: { $0.identifier == memberID && $0.enabled }) else { return nil }
                let label = child.kind == "direct" ? "直连 (DIRECT)" : (child.kind == "wireguard" ? "WireGuard · \(child.title)" : child.title)
                return (memberID, label)
            }
        case "single":
            let ids = udp ? RouteNodePool.udpNodeIDs(in: obj) : RouteNodePool.primaryNodeIDs(in: obj)
            let nodesByID = Dictionary(nodeItems.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
            let enabledIDs = ids.filter { nodesByID[$0]?.enabled == true }
            guard enabledIDs.count >= 2 else { return [] }
            let byName = Dictionary(grouping: enabledIDs, by: { nodesByID[$0]?.title ?? $0 })
            var result: [(id: String, label: String)] = enabledIDs.map { id in
                let name = nodesByID[id]?.title ?? id
                let duplicate = (byName[name]?.count ?? 0) > 1 || name == "自动选优" || name == "智能切换"
                let label = duplicate ? "\(name) · \(id)" : name
                return (id, label)
            }
            result.append((SelectorAutoDraft.urltestTarget, "自动选优 (urltest)"))
            return result
        default:
            return []
        }
    }
}

struct SelectorAutoManagerTarget: Identifiable {
    let routeID: String
    let udp: Bool
    let title: String

    var id: String { SelectorAutoDraft.statusKey(route: routeID, udp: udp) }

    init(id routeID: String, udp: Bool = false, title: String) {
        self.routeID = routeID
        self.udp = udp
        self.title = title
    }
}

struct SelectorAutoEditorTarget: Identifiable {
    let routeID: String
    let udp: Bool
    let title: String
    let policyID: String? // nil = create new policy

    var id: String {
        let base = SelectorAutoDraft.statusKey(route: routeID, udp: udp)
        if let policyID { return "\(base)#edit:\(policyID)" }
        return "\(base)#new"
    }

    init(id routeID: String, udp: Bool = false, title: String, policyID: String? = nil) {
        self.routeID = routeID
        self.udp = udp
        self.title = title
        self.policyID = policyID
    }
}

struct SelectorAutoManagerSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var monitor: TelemetryMonitor = .shared
    let routeID: String
    let udp: Bool
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var editingTarget: SelectorAutoEditorTarget?
    @State private var selectedKey: String?
    @State private var pendingDelete: SelectorAutoDraft?

    private var policies: [SelectorAutoDraft] {
        model.selectorAutos(for: routeID, udp: udp)
    }

    private var selectedPolicy: SelectorAutoDraft? {
        guard let selectedKey else { return nil }
        return policies.first { $0.policyKey == selectedKey }
    }

    private func fallbackLabel(for id: String, members: [(id: String, label: String)]) -> String {
        if id == SelectorAutoDraft.urltestTarget { return "自动选优" }
        return members.first(where: { $0.id == id })?.label ?? id
    }

    var body: some View {
        let members = model.selectorMemberChoices(for: routeID, udp: udp)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("智能切换策略").font(.headline)
                Text(title).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)
            Divider()

            if policies.isEmpty {
                emptyState
            } else {
                List(selection: $selectedKey) {
                    ForEach(policies, id: \.policyKey) { policy in
                        policyRow(policy, fallbackText: fallbackLabel(for: policy.fallback, members: members))
                            .tag(policy.policyKey)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
                .contextMenu(forSelectionType: String.self) { keys in
                    if let key = keys.first, let policy = policies.first(where: { $0.policyKey == key }) {
                        Button("编辑…") {
                            editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: policy.id)
                        }
                        Button(policy.defaultAuto ? "取消默认" : "设为默认") {
                            model.setDefaultSelectorAuto(routeID: routeID, udp: udp, policyID: policy.defaultAuto ? nil : policy.id)
                        }
                        Divider()
                        Button("删除…", role: .destructive) {
                            pendingDelete = policy
                        }
                    }
                } primaryAction: { keys in
                    if let key = keys.first, let policy = policies.first(where: { $0.policyKey == key }) {
                        editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: policy.id)
                    }
                }
                .onDeleteCommand {
                    if let selected = selectedPolicy {
                        pendingDelete = selected
                    }
                }

                Divider()
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Button {
                            editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: nil)
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 22, height: 20)
                        }
                        .disabled(policies.count >= SelectorAutoDraft.maxPerGroup)
                        .help("新建智能切换策略")
                        .accessibilityLabel("新建策略")

                        Button {
                            pendingDelete = selectedPolicy
                        } label: {
                            Image(systemName: "minus")
                                .frame(width: 22, height: 20)
                        }
                        .disabled(selectedPolicy == nil)
                        .help("删除所选策略")
                        .accessibilityLabel("删除所选策略")
                    }
                    .buttonStyle(.borderless)

                    Divider().frame(height: 14)

                    if let chosen = selectedPolicy {
                        Button("编辑…") {
                            editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: chosen.id)
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        Button(chosen.defaultAuto ? "取消默认" : "设为默认") {
                            model.setDefaultSelectorAuto(routeID: routeID, udp: udp, policyID: chosen.defaultAuto ? nil : chosen.id)
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                    } else {
                        Text("双击或右键策略可编辑；仅激活中的策略会在后台探测。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.bar)
            }

            Divider()
            HStack {
                Text("共 \(policies.count) / \(SelectorAutoDraft.maxPerGroup) 条 · 仅保存在本机")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 580, minHeight: 360, idealHeight: 420)
        .sheet(item: $editingTarget) { target in
            SelectorAutoEditor(model: model, routeID: target.routeID, udp: target.udp, title: target.title, policyID: target.policyID)
        }
        .confirmationDialog(
            "删除策略「\(pendingDelete?.displayName ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let target = pendingDelete {
                    model.removeSelectorAuto(routeID: routeID, udp: udp, policyID: target.id)
                    if selectedKey == target.policyKey { selectedKey = nil }
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("此操作会从工作副本中移除该策略，保存并应用后生效。")
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if #available(macOS 14.0, *) {
            ContentUnavailableView {
                Label("尚未配置智能切换策略", systemImage: "wand.and.stars")
            } description: {
                Text("添加基于目标 DNS、TCP/HTTP 探针或 Starlark 脚本的策略后，可在分流图「切换策略」列一键切换。")
            } actions: {
                Button("新建策略…") {
                    editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: nil)
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "wand.and.stars").font(.largeTitle).foregroundStyle(.secondary)
                Text("尚未配置智能切换策略").font(.headline)
                Text("添加基于目标 DNS、TCP/HTTP 探针或 Starlark 脚本的策略后，可在分流图「切换策略」列一键切换。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                Button("新建策略…") {
                    editingTarget = SelectorAutoEditorTarget(id: routeID, udp: udp, title: title, policyID: nil)
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    private func policyRow(_ policy: SelectorAutoDraft, fallbackText: String) -> some View {
        let status = model.isRunning ? monitor.smartSwitches.values.first(where: { $0.autoTag == policy.compiledTag }) : nil
        let dotColor: Color = {
            guard let status, status.active else { return Color.secondary.opacity(0.45) }
            return status.error.isEmpty ? .green : .orange
        }()
        let modeText = policy.mode == "script" ? "Starlark 脚本" : "规则 · \(policy.rules.count) 条"
        return HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(policy.displayName).fontWeight(.medium)
                    if policy.defaultAuto {
                        Text("默认")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(modeText) · 兜底 \(fallbackText) · \(policy.intervalSeconds) 秒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let status {
                    if !status.active {
                        Text("待命 · 切换到此策略时自动探测")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else if !status.error.isEmpty || !status.detail.isEmpty {
                        Text(status.error.isEmpty ? status.detail : "探测异常：\(status.error)")
                            .font(.caption)
                            .foregroundStyle(status.error.isEmpty ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

struct SelectorAutoEditor: View {
    @ObservedObject var model: AppModel
    let routeID: String
    let udp: Bool
    let title: String
    let editingPolicyID: String?
    @Environment(\.dismiss) private var dismiss

    @State private var draft: SelectorAutoDraft
    @State private var testing = false
    @State private var testTask: Task<Void, Never>?
    @State private var testOutput: SmartSwitchProbeOutput?
    @State private var testError: String?
    @State private var copiedMemberID: String?
    @State private var showScheduling = false
    @State private var showAPIHelp = false
    @State private var confirmDelete = false

    private let members: [(id: String, label: String)]
    private let hasExisting: Bool
    private let isNodePool: Bool

    init(model: AppModel, routeID: String, udp: Bool = false, title: String, policyID: String? = nil) {
        self.model = model
        self.routeID = routeID
        self.udp = udp
        self.title = title
        let list = model.selectorMemberChoices(for: routeID, udp: udp)
        self.members = list
        let pool = model.selectorSmartSwitchIsNodePool(routeID: routeID)
        self.isNodePool = pool
        let existing: SelectorAutoDraft?
        if let policyID {
            existing = model.selectorAuto(for: routeID, udp: udp, policyID: policyID)
        } else {
            existing = nil
        }
        self.editingPolicyID = existing?.id
        self.hasExisting = existing != nil
        let primary = list.first?.id ?? ""
        let defaultFallback = pool && list.contains(where: { $0.id == SelectorAutoDraft.urltestTarget })
            ? SelectorAutoDraft.urltestTarget
            : (list.dropFirst().first?.id ?? primary)
        let starterScript = pool
            ? SelectorAutoDraft.defaultPoolScript(primary: primary, fallback: defaultFallback)
            : SelectorAutoDraft.defaultCampusDNSScript(primary: primary, fallback: defaultFallback)
        if var loaded = existing {
            if loaded.rules.isEmpty {
                loaded.rules = [SelectorAutoRuleDraft(name: "目标 DNS 可达", target: primary, probes: [SelectorAutoProbeDraft()])]
            }
            if loaded.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loaded.script = starterScript
            }
            _draft = State(initialValue: loaded)
            _showScheduling = State(initialValue: loaded.intervalSeconds != 30 || loaded.failThreshold != 2)
        } else {
            let newID = model.nextSmartPolicyID(for: routeID, udp: udp)
            let existingList = model.selectorAutos(for: routeID, udp: udp)
            let defaultName = existingList.isEmpty ? (pool ? "按环境选节点" : "DNS 可达切换") : "智能策略 \(existingList.count + 1)"
            let initialRules: [SelectorAutoRuleDraft] = [
                SelectorAutoRuleDraft(
                    name: pool ? "内网 DNS 可达选指定节点" : "目标 DNS 可达直连",
                    target: primary,
                    probes: [SelectorAutoProbeDraft(kind: "dns", server: "", domain: "")]
                )
            ]
            _draft = State(initialValue: SelectorAutoDraft(
                id: newID,
                name: defaultName,
                route: routeID,
                udp: udp,
                mode: "rules",
                defaultAuto: existingList.isEmpty,
                fallback: defaultFallback,
                intervalSeconds: 30,
                failThreshold: 2,
                rules: initialRules,
                script: starterScript
            ))
        }
    }

    private func memberLabel(_ id: String) -> String {
        members.first { $0.id == id }?.label ?? id
    }

    private var canSave: Bool {
        guard !draft.fallback.isEmpty, members.contains(where: { $0.id == draft.fallback }) else { return false }
        if draft.mode == "script" {
            return !draft.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !draft.rules.isEmpty && draft.rules.allSatisfy { !$0.target.isEmpty && !$0.probes.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hasExisting ? "编辑「\(draft.displayName)」" : "新建智能切换策略")
                        .font(.headline)
                    Text("\(title) · 经物理网卡直连探测")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu("套用模板") {
                    Button("目标 DNS 可达直连 / 不可达切备用（如校园 DNS）") { applyCampusDNSTemplate() }
                    Button("Starlark 脚本 · 目标 DNS 可达切换") { applyCampusScriptTemplate() }
                    if isNodePool {
                        Button("Starlark 脚本 · 内网 DNS 选指定节点，其余自动选优") { applyPoolScriptTemplate() }
                    }
                    Divider()
                    Button("家庭路由器 DNS TXT（防泛解析误判）") { applyHomeDNSTemplate() }
                    Button("家庭路由器 HTTPS 证书指纹") { applyHomeHTTPSTemplate() }
                    Button("Starlark 脚本 · 家庭路由器 TXT 示例") { applyScriptTemplate() }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()

            Form {
                Section("基本设置") {
                    TextField("策略名称", text: $draft.name, prompt: Text("例如：校园 DNS / 家庭内网"))

                    Picker("探测方式", selection: $draft.mode) {
                        Text("规则探测").tag("rules")
                        Text("Starlark 脚本").tag("script")
                    }
                    .pickerStyle(.segmented)

                    Picker("兜底出口", selection: $draft.fallback) {
                        ForEach(members, id: \.id) { member in
                            Text(member.label).tag(member.id)
                        }
                    }

                    Toggle("启动时默认启用此策略", isOn: $draft.defaultAuto)

                    DisclosureGroup(isExpanded: $showScheduling) {
                        LabeledContent("复查间隔") {
                            HStack(spacing: 6) {
                                TextField("", value: $draft.intervalSeconds, format: .number)
                                    .frame(width: 56)
                                    .multilineTextAlignment(.trailing)
                                Text("秒").foregroundStyle(.secondary)
                                Stepper("", value: $draft.intervalSeconds, in: 5...3600, step: 5)
                                    .labelsHidden()
                            }
                        }
                        .onChange(of: draft.intervalSeconds) { newValue in
                            let clamped = min(3600, max(5, newValue))
                            if clamped != newValue { draft.intervalSeconds = clamped }
                        }

                        LabeledContent("切回兜底防抖") {
                            HStack(spacing: 6) {
                                TextField("", value: $draft.failThreshold, format: .number)
                                    .frame(width: 44)
                                    .multilineTextAlignment(.trailing)
                                Text("次").foregroundStyle(.secondary)
                                Stepper("", value: $draft.failThreshold, in: 1...10)
                                    .labelsHidden()
                            }
                        }
                        .onChange(of: draft.failThreshold) { newValue in
                            let clamped = min(10, max(1, newValue))
                            if clamped != newValue { draft.failThreshold = clamped }
                        }

                        Text("切 Wi-Fi 或唤醒时会立即重测；命中分支立刻切换，未命中需连续确认后再切兜底。")
                            .font(.caption).foregroundStyle(.secondary)
                    } label: {
                        LabeledContent("调度与防抖") {
                            Text("每 \(draft.intervalSeconds) 秒 · 防抖 \(draft.failThreshold) 次")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if draft.mode == "rules" {
                    rulesSections
                } else {
                    scriptSection
                }

                testSection
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if hasExisting, editingPolicyID != nil {
                    Button("删除此策略", role: .destructive) {
                        confirmDelete = true
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    model.upsertSelectorAuto(draft, replacingPolicyID: editingPolicyID)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 540, idealHeight: 640)
        .confirmationDialog(
            "删除策略「\(draft.displayName)」？",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let existingID = editingPolicyID {
                    model.removeSelectorAuto(routeID: routeID, udp: udp, policyID: existingID)
                }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作会从工作副本中移除该策略，保存并应用后生效。")
        }
        .onDisappear {
            testTask?.cancel()
            testTask = nil
        }
    }

    @ViewBuilder
    private var rulesSections: some View {
        ForEach($draft.rules) { $rule in
            let ruleID = rule.id
            let ordinal = (draft.rules.firstIndex(where: { $0.id == ruleID }) ?? 0) + 1
            Section {
                TextField("分支名称", text: $rule.name, prompt: Text("可选，例如：校园网直连"))

                Picker("命中时切到", selection: $rule.target) {
                    ForEach(members, id: \.id) { member in
                        Text(member.label).tag(member.id)
                    }
                }

                ForEach($rule.probes) { $probe in
                    let probeID = probe.id
                    let probeOrdinal = (rule.probes.firstIndex(where: { $0.id == probeID }) ?? 0) + 1
                    SelectorAutoProbeRows(
                        probe: $probe,
                        index: probeOrdinal,
                        totalCount: rule.probes.count,
                        onRemove: { rule.probes.removeAll { $0.id == probeID } }
                    )
                }

                Button {
                    rule.probes.append(SelectorAutoProbeDraft(kind: "dns"))
                } label: {
                    Label("添加探针", systemImage: "plus")
                }
                .disabled(rule.probes.count >= 8)
            } header: {
                HStack {
                    Text(draft.rules.count == 1 ? "条件分支" : "条件分支 \(ordinal)")
                    Spacer()
                    if draft.rules.count > 1 {
                        Button(role: .destructive) {
                            draft.rules.removeAll { $0.id == ruleID }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("删除此条件分支")
                        .accessibilityLabel("删除条件分支 \(ordinal)")
                    }
                }
            }
        }

        Section {
            Button {
                let target = members.first?.id ?? draft.fallback
                draft.rules.append(SelectorAutoRuleDraft(name: "", target: target, probes: [SelectorAutoProbeDraft()]))
            } label: {
                Label("添加条件分支", systemImage: "plus.circle")
            }
            .disabled(draft.rules.count >= 16)
        } footer: {
            Text("按从上到下顺序匹配第一条命中的分支；同分支内所有探针需同时满足（AND），均未命中时走上方兜底出口。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var scriptSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Menu("复制成员 ID") {
                        ForEach(members, id: \.id) { member in
                            Button("\(member.label) — \(member.id)") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(member.id, forType: .string)
                                copiedMemberID = member.id
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    if let copiedMemberID {
                        Text("已复制 \(copiedMemberID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        showAPIHelp.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("查看 Starlark 脚本接口说明")
                    .accessibilityLabel("脚本接口说明")
                    .popover(isPresented: $showAPIHelp, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Starlark 探测脚本接口").font(.headline)
                            Text("定义 def select(ctx): 并返回成员 ID 或 None（走兜底出口）。")
                                .font(.callout)
                            Text("""
                            • ctx.dns(server, domain, qtype="A", timeout_ms=1000)
                            • ctx.tcp(host, port, timeout_ms=800)
                            • ctx.http(url, tls_sha256="", insecure=False)
                            • ctx.wan() / ctx.in_subnet(cidr)
                            """)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(14)
                        .frame(width: 390, alignment: .leading)
                    }
                }

                TextEditor(text: $draft.script)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 195)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.75))
            }
            .padding(.vertical, 2)
        } header: {
            Text("Starlark 探测脚本")
        } footer: {
            Text("定义 def select(ctx): 并返回出口成员 ID 或 None（兜底）。点击右上角「?」查看可用探针 API。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var testSection: some View {
        Section("实时测试") {
            HStack(spacing: 8) {
                Button {
                    runDryTest()
                } label: {
                    Label("立即测试探针", systemImage: "play.circle")
                }
                .disabled(testing || !canSave)
                if testing {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if let wan = testOutput?.wan, !wan.interface.isEmpty {
                    Text("物理网卡 \(wan.interface) · \(wan.ips.joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let err = testError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            } else if let out = testOutput {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: out.error.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(out.error.isEmpty ? (out.usedFallback ? Color.orange : Color.green) : Color.red)
                        Text("结果：\(memberLabel(out.target))（\(out.target)）")
                            .fontWeight(.medium)
                        if out.latencyMS > 0 {
                            Text("\(out.latencyMS) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if !out.matchedRule.isEmpty {
                        Text("命中：\(out.matchedRule)").font(.caption).foregroundStyle(.secondary)
                    }
                    if !out.detail.isEmpty {
                        Text(out.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    if !out.error.isEmpty {
                        Text("错误：\(out.error)").font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
    }

    private func runDryTest() {
        testTask?.cancel()
        testing = true
        testError = nil
        let configJSON = draft.json
        let memberIDs = members.map(\.id)
        testTask = Task {
            do {
                let result = try await NEBackendClient.testSelectorAuto(config: configJSON, members: memberIDs)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    testOutput = result
                    testing = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    testError = error.localizedDescription
                    testing = false
                }
            }
        }
    }

    private func defaultFallbackID(excluding primary: String) -> String {
        if isNodePool, members.contains(where: { $0.id == SelectorAutoDraft.urltestTarget }) {
            return SelectorAutoDraft.urltestTarget
        }
        return members.first(where: { $0.id != primary })?.id ?? primary
    }

    private func applyHomeDNSTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = "家庭路由器 TXT" }
        draft.mode = "rules"
        draft.fallback = fallback
        draft.rules = [SelectorAutoRuleDraft(
            name: "家庭路由器 TXT 标识",
            target: primary,
            probes: [SelectorAutoProbeDraft(kind: "dns", server: "192.168.1.1", domain: "probe.home.arpa", qtype: "TXT", expectText: "home-lan-token")]
        )]
    }

    private func applyCampusDNSTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = "校园 DNS" }
        draft.mode = "rules"
        draft.fallback = fallback
        draft.rules = [SelectorAutoRuleDraft(
            name: "目标 DNS 可达直连",
            target: primary,
            probes: [SelectorAutoProbeDraft(kind: "dns", server: "10.0.0.53", domain: "intranet.campus.example", timeoutMS: "800")]
        )]
    }

    private func applyCampusScriptTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = "校园 DNS 脚本" }
        draft.mode = "script"
        draft.fallback = fallback
        draft.script = SelectorAutoDraft.defaultCampusDNSScript(primary: primary, fallback: fallback)
    }

    private func applyHomeHTTPSTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = "家庭 HTTPS 指纹" }
        draft.mode = "rules"
        draft.fallback = fallback
        draft.rules = [SelectorAutoRuleDraft(
            name: "家庭路由器 HTTPS 证书指纹",
            target: primary,
            probes: [SelectorAutoProbeDraft(kind: "http", url: "https://192.168.1.1/", tlsSHA256: "", insecure: false)]
        )]
    }

    private func applyScriptTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        draft.mode = "script"
        draft.fallback = fallback
        draft.script = SelectorAutoDraft.defaultScript(primary: primary, fallback: fallback)
    }

    private func applyPoolScriptTemplate() {
        let primary = members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        draft.mode = "script"
        draft.fallback = fallback
        draft.script = SelectorAutoDraft.defaultPoolScript(primary: primary, fallback: fallback)
    }
}

private struct SelectorAutoProbeRows: View {
    @Binding var probe: SelectorAutoProbeDraft
    let index: Int
    let totalCount: Int
    let onRemove: () -> Void

    @State private var showAdvanced: Bool

    init(probe: Binding<SelectorAutoProbeDraft>, index: Int, totalCount: Int, onRemove: @escaping () -> Void) {
        self._probe = probe
        self.index = index
        self.totalCount = totalCount
        self.onRemove = onRemove
        let value = probe.wrappedValue
        let hasAdv: Bool
        switch value.kind {
        case "dns":
            hasAdv = value.qtype.uppercased() != "A"
                || !value.port.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !value.expectIPs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !value.expectText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !value.timeoutMS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || value.negate
        case "tcp":
            hasAdv = !value.timeoutMS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.negate
        case "http":
            hasAdv = !value.expectStatus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || value.insecure
                || !value.timeoutMS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || value.negate
        default:
            hasAdv = false
        }
        _showAdvanced = State(initialValue: hasAdv)
    }

    private var advancedSummary: String {
        var parts: [String] = []
        switch probe.kind {
        case "dns":
            let port = probe.port.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append("端口 \(port.isEmpty ? "53" : port)")
            parts.append("\(probe.qtype.uppercased().isEmpty ? "A" : probe.qtype.uppercased()) 记录")
            if probe.qtype.uppercased() == "TXT" {
                if !probe.expectText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append("校验 TXT") }
            } else if !probe.expectIPs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("校验 IP")
            }
        case "http":
            let st = probe.expectStatus.trimmingCharacters(in: .whitespacesAndNewlines)
            if !st.isEmpty { parts.append("状态码 \(st)") }
            if probe.insecure { parts.append("跳过 CA") }
        default:
            break
        }
        let ms = probe.timeoutMS.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ms.isEmpty { parts.append("\(ms) ms") }
        if probe.negate { parts.append("取反") }
        return parts.isEmpty ? "默认" : parts.joined(separator: " · ")
    }

    var body: some View {
        let insecureWithoutFP = probe.kind == "http" && probe.insecure && probe.tlsSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if totalCount > 1 {
            HStack {
                Text("探针 \(index)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("移除探针 \(index)")
                .accessibilityLabel("移除探针 \(index)")
            }
            .padding(.top, index > 1 ? 6 : 0)
        }

        Picker("探针类型", selection: $probe.kind) {
            Text("DNS 查询").tag("dns")
            Text("TCP 端口").tag("tcp")
            Text("HTTP / HTTPS").tag("http")
            Text("物理网卡网段").tag("subnet")
        }

        switch probe.kind {
        case "dns":
            TextField("DNS 服务器", text: $probe.server, prompt: Text("例如 10.0.0.53"))
            TextField("查询域名", text: $probe.domain, prompt: Text("例如 intranet.campus.example"))
            DisclosureGroup(isExpanded: $showAdvanced) {
                Picker("记录类型", selection: $probe.qtype) {
                    Text("A（IPv4）").tag("A")
                    Text("AAAA（IPv6）").tag("AAAA")
                    Text("TXT（文本记录）").tag("TXT")
                }
                if probe.qtype.uppercased() == "TXT" {
                    TextField("期望 TXT 文本", text: $probe.expectText, prompt: Text("防泛解析误判，逗号分隔"))
                } else {
                    TextField("期望 IP / 网段", text: $probe.expectIPs, prompt: Text("可选，留空表示有解析即命中"))
                }
                TextField("端口", text: $probe.port, prompt: Text("默认 53"))
                TextField("超时 (ms)", text: $probe.timeoutMS, prompt: Text("默认 1000"))
                Toggle("条件取反（探测失败时命中）", isOn: $probe.negate)
            } label: {
                LabeledContent("更多选项") {
                    Text(advancedSummary).foregroundStyle(.secondary)
                }
            }
        case "tcp":
            TextField("目标 IP", text: $probe.server, prompt: Text("例如 10.0.0.1"))
            TextField("端口", text: $probe.port, prompt: Text("例如 22 或 80"))
            DisclosureGroup(isExpanded: $showAdvanced) {
                TextField("超时 (ms)", text: $probe.timeoutMS, prompt: Text("默认 800"))
                Toggle("条件取反（连接失败时命中）", isOn: $probe.negate)
            } label: {
                LabeledContent("更多选项") {
                    Text(advancedSummary).foregroundStyle(.secondary)
                }
            }
        case "http":
            TextField("目标 URL", text: $probe.url, prompt: Text("例如 https://192.168.1.1/"))
            TextField("证书 SHA-256 指纹", text: $probe.tlsSHA256, prompt: Text("可选，64 位十六进制，防撞网段"))
            DisclosureGroup(isExpanded: $showAdvanced) {
                TextField("期望状态码", text: $probe.expectStatus, prompt: Text("可选，如 200, 302"))
                Toggle("跳过 CA 校验", isOn: $probe.insecure)
                if insecureWithoutFP {
                    Label("仅跳过 CA 校验而不填证书指纹，无法区分陌生网络中同 IP 的设备。", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                TextField("超时 (ms)", text: $probe.timeoutMS, prompt: Text("默认 1500"))
                Toggle("条件取反（请求失败时命中）", isOn: $probe.negate)
            } label: {
                LabeledContent("更多选项") {
                    Text(advancedSummary).foregroundStyle(.secondary)
                }
            }
        case "subnet":
            TextField("物理网卡网段", text: $probe.cidrs, prompt: Text("如 10.88.0.0/24, 192.168.50.0/24"))
            Toggle("条件取反（不在该网段时命中）", isOn: $probe.negate)
        default:
            EmptyView()
        }
    }
}
