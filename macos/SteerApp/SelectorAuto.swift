// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

struct SmartSwitchRuntimeStatus: Decodable, Hashable, Sendable {
    let routeID: String
    let udp: Bool
    let groupTag: String
    let autoTag: String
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
        case udp, mode, target, detail, error
        case routeID = "route_id"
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
        udp = try c.decodeIfPresent(Bool.self, forKey: .udp) ?? false
        groupTag = try c.decodeIfPresent(String.self, forKey: .groupTag) ?? ""
        autoTag = try c.decodeIfPresent(String.self, forKey: .autoTag) ?? ""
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

    static func statusKey(route: String, udp: Bool) -> String {
        udp ? "\(route):udp" : route
    }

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

    init(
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
            # 示例：在校园网/受限网段优先使用 TCP 稳定节点，其余环境交回「自动选优」(@auto)
            if ctx.in_subnet("10.0.0.0/8"):
                print("命中受限内网段，切到指定节点")
                return "\(primary)"
            return "\(fallback)"
        """
    }
}

extension AppModel {
    var selectorAutos: [SelectorAutoDraft] {
        (draftValue(in: "main", key: "selector_autos")?.arrayValue ?? []).compactMap(SelectorAutoDraft.init)
    }

    func selectorAuto(for routeID: String, udp: Bool = false) -> SelectorAutoDraft? {
        selectorAutos.first { $0.route == routeID && $0.udp == udp }
    }

    func updateSelectorAuto(_ routeID: String, udp: Bool = false, value: SelectorAutoDraft?) {
        guard value == nil || (value?.route == routeID && value?.udp == udp) else { return }
        var records = draftValue(in: "main", key: "selector_autos")?.arrayValue ?? []
        let pos = records.firstIndex {
            guard let item = SelectorAutoDraft($0) else { return false }
            return item.route == routeID && item.udp == udp
        } ?? records.count
        records.removeAll {
            guard let item = SelectorAutoDraft($0) else { return false }
            return item.route == routeID && item.udp == udp
        }
        if let value { records.insert(value.json, at: min(pos, records.count)) }
        setDraftValue(in: "main", key: "selector_autos", value: records.isEmpty ? nil : .array(records))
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

struct SelectorAutoEditorTarget: Identifiable {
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

struct SelectorAutoEditor: View {
    @ObservedObject var model: AppModel
    let routeID: String
    let udp: Bool
    let title: String
    @Environment(\.dismiss) private var dismiss

    @State private var draft: SelectorAutoDraft
    @State private var testing = false
    @State private var testTask: Task<Void, Never>?
    @State private var testOutput: SmartSwitchProbeOutput?
    @State private var testError: String?
    @State private var copiedMemberID: String?

    private let members: [(id: String, label: String)]
    private let hasExisting: Bool
    private let isNodePool: Bool

    init(model: AppModel, routeID: String, udp: Bool = false, title: String) {
        self.model = model
        self.routeID = routeID
        self.udp = udp
        self.title = title
        let list = model.selectorMemberChoices(for: routeID, udp: udp)
        self.members = list
        let pool = model.selectorSmartSwitchIsNodePool(routeID: routeID)
        self.isNodePool = pool
        let existing = model.selectorAuto(for: routeID, udp: udp)
        self.hasExisting = existing != nil
        let primary = list.first?.id ?? ""
        let defaultFallback = pool && list.contains(where: { $0.id == SelectorAutoDraft.urltestTarget })
            ? SelectorAutoDraft.urltestTarget
            : (list.dropFirst().first?.id ?? primary)
        let starterScript = pool
            ? SelectorAutoDraft.defaultPoolScript(primary: primary, fallback: defaultFallback)
            : SelectorAutoDraft.defaultScript(primary: primary, fallback: defaultFallback)
        if var loaded = existing {
            if loaded.rules.isEmpty {
                loaded.rules = [SelectorAutoRuleDraft(name: "主环境", target: primary, probes: [SelectorAutoProbeDraft()])]
            }
            if loaded.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loaded.script = starterScript
            }
            _draft = State(initialValue: loaded)
        } else {
            let initialRules: [SelectorAutoRuleDraft] = pool
                ? [SelectorAutoRuleDraft(name: "受限内网选指定节点", target: primary, probes: [
                    SelectorAutoProbeDraft(kind: "subnet", cidrs: "10.0.0.0/8")
                ])]
                : [SelectorAutoRuleDraft(name: "家庭路由器 TXT 标识", target: primary, probes: [
                    SelectorAutoProbeDraft(kind: "dns", server: "192.168.1.1", domain: "probe.home.arpa", qtype: "TXT", expectText: "home-lan-token")
                ])]
            _draft = State(initialValue: SelectorAutoDraft(
                route: routeID,
                udp: udp,
                mode: "rules",
                defaultAuto: true,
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
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("智能切换 · \(title)").font(.title2.weight(.semibold))
                    Text("探针经当前物理网卡直连发出（绕过 TUN 与 WireGuard），命中后热切换该出口组的「智能切换」选项。仅保存在本机，订阅刷新不会覆盖。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu("套用模板") {
                    if isNodePool {
                        Button("受限内网选指定节点，其余自动选优（Starlark）") { applyPoolScriptTemplate() }
                        Divider()
                    }
                    Button("家庭路由器 DNS TXT（防泛解析误判）") { applyHomeDNSTemplate() }
                    Button("内网 / 校园 DNS（占位示例）") { applyCampusDNSTemplate() }
                    Button("家庭路由器 HTTPS 证书指纹") { applyHomeHTTPSTemplate() }
                    Divider()
                    Button("Starlark 脚本 · 家庭路由器示例") { applyScriptTemplate() }
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
            }
            .padding(18)
            Divider()

            Form {
                Section("基本策略") {
                    Picker("探测方式", selection: $draft.mode) {
                        Text("规则探测（DNS / TCP / HTTP / 网段）").tag("rules")
                        Text("开放脚本（内嵌 Starlark 沙盒）").tag("script")
                    }
                    .pickerStyle(.segmented)

                    Toggle("默认启用「智能切换」", isOn: $draft.defaultAuto)

                    Picker("兜底出口（未命中或异常时）", selection: $draft.fallback) {
                        ForEach(members, id: \.id) { member in
                            Text("\(member.label) (\(member.id))").tag(member.id)
                        }
                    }

                    HStack(spacing: 16) {
                        Stepper("复查间隔：\(draft.intervalSeconds) 秒", value: $draft.intervalSeconds, in: 5...3600, step: 5)
                        Stepper("防抖次数：\(draft.failThreshold) 次", value: $draft.failThreshold, in: 1...10)
                    }
                    Text("物理网卡或地址变化时会短暂等待网络稳定再探测；命中主分支立即切换，未命中切兜底会短间隔重试，避免刚连 Wi-Fi 误切。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if draft.mode == "rules" {
                    rulesSection
                } else {
                    scriptSection
                }

                testSection
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if hasExisting {
                    Button("移除智能切换", role: .destructive) {
                        model.updateSelectorAuto(routeID, udp: udp, value: nil)
                        dismiss()
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确定") {
                    model.updateSelectorAuto(routeID, udp: udp, value: draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 660, height: 640)
        .onDisappear {
            testTask?.cancel()
            testTask = nil
        }
    }

    private var rulesSection: some View {
        Section {
            ForEach($draft.rules) { $rule in
                let ruleID = rule.id
                let ordinal = (draft.rules.firstIndex(where: { $0.id == ruleID }) ?? 0) + 1
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("分支 \(ordinal)").font(.subheadline.weight(.semibold))
                        TextField("名称（可选）", text: $rule.name)
                            .textFieldStyle(.roundedBorder)
                        Picker("切到", selection: $rule.target) {
                            ForEach(members, id: \.id) { member in
                                Text(member.label).tag(member.id)
                            }
                        }
                        .frame(maxWidth: 210)
                        if draft.rules.count > 1 {
                            Button {
                                draft.rules.removeAll { $0.id == ruleID }
                            } label: {
                                Image(systemName: "trash").foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .help("删除该分支")
                        }
                    }

                    ForEach($rule.probes) { $probe in
                        let probeID = probe.id
                        probeEditorRow(probe: $probe, canRemove: rule.probes.count > 1) {
                            rule.probes.removeAll { $0.id == probeID }
                        }
                    }

                    Button {
                        rule.probes.append(SelectorAutoProbeDraft(kind: "dns"))
                    } label: {
                        Label("添加且（AND）探针", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(rule.probes.count >= 8)
                }
                .padding(.vertical, 4)
            }

            Button {
                let target = members.first?.id ?? draft.fallback
                draft.rules.append(SelectorAutoRuleDraft(name: "", target: target, probes: [SelectorAutoProbeDraft()]))
            } label: {
                Label("添加条件分支", systemImage: "plus.circle.fill")
            }
            .disabled(draft.rules.count >= 16)
        } header: {
            Text("条件分支（按顺序命中第一条；同分支内所有探针需同时满足）")
        }
    }

    private func probeEditorRow(
        probe: Binding<SelectorAutoProbeDraft>,
        canRemove: Bool,
        onRemove: @escaping () -> Void
    ) -> some View {
        let value = probe.wrappedValue
        let insecureWithoutFP = value.kind == "http" && value.insecure && value.tlsSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("类型", selection: probe.kind) {
                    Text("DNS 查询").tag("dns")
                    Text("TCP 端口").tag("tcp")
                    Text("HTTP / HTTPS").tag("http")
                    Text("物理网卡网段").tag("subnet")
                }
                .labelsHidden()
                .frame(width: 125)

                Toggle("取反", isOn: probe.negate)
                    .toggleStyle(.checkbox)

                Spacer()
                Text("超时 ms").font(.caption).foregroundStyle(.secondary)
                TextField("默认", text: probe.timeoutMS)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 68)

                if canRemove {
                    Button(action: onRemove) {
                        Image(systemName: "minus.circle").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }

            switch value.kind {
            case "dns":
                HStack(spacing: 8) {
                    TextField("DNS 服务器 IP（如 192.168.1.1）", text: probe.server)
                        .textFieldStyle(.roundedBorder)
                    TextField("端口 53", text: probe.port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                    Picker("", selection: probe.qtype) {
                        Text("A").tag("A")
                        Text("AAAA").tag("AAAA")
                        Text("TXT").tag("TXT")
                    }
                    .labelsHidden()
                    .frame(width: 68)
                }
                HStack(spacing: 8) {
                    TextField("查询域名（如 probe.home.arpa）", text: probe.domain)
                        .textFieldStyle(.roundedBorder)
                    if value.qtype.uppercased() == "TXT" {
                        TextField("期望 TXT 文本（防泛解析误判）", text: probe.expectText)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        TextField("期望 IP/网段（可选，逗号分隔）", text: probe.expectIPs)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            case "tcp":
                HStack(spacing: 8) {
                    TextField("目标 IP（如 192.168.1.1）", text: probe.server)
                        .textFieldStyle(.roundedBorder)
                    TextField("端口（如 22 / 80）", text: probe.port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                }
            case "http":
                HStack(spacing: 8) {
                    TextField("IP URL（如 https://192.168.1.1/）", text: probe.url)
                        .textFieldStyle(.roundedBorder)
                    TextField("状态码（可选如 200,302）", text: probe.expectStatus)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 165)
                }
                HStack(spacing: 8) {
                    TextField("HTTPS 证书 SHA-256 指纹（64 位十六进制，防撞网段）", text: probe.tlsSHA256)
                        .textFieldStyle(.roundedBorder)
                    Toggle("跳过 CA 校验", isOn: probe.insecure)
                        .toggleStyle(.checkbox)
                }
                if insecureWithoutFP {
                    Label("仅跳过 CA 校验而不填证书指纹，无法区分陌生网络中同 IP（如 192.168.1.1）的路由器。", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            case "subnet":
                TextField("物理网卡 CIDR 网段（如 10.88.0.0/24, 192.168.50.0/24）", text: probe.cidrs)
                    .textFieldStyle(.roundedBorder)
            default:
                EmptyView()
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var scriptSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("可返回成员 ID（点击复制）：").font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(members, id: \.id) { member in
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(member.id, forType: .string)
                                    copiedMemberID = member.id
                                } label: {
                                    Text(copiedMemberID == member.id ? "已复制 \(member.id)" : "\(member.label): \(member.id)")
                                        .font(.caption.monospaced())
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }

                TextEditor(text: $draft.script)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 195)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))

                Text("""
                运行在进程内 Starlark 沙盒（无文件/命令权限，单次上限 50000 步、8 次网络探测、5 秒超时与内存增长监控；请勿粘贴不可信脚本）。
                必须定义 `def select(ctx):` 并返回成员路由 ID 或 `None`（使用兜底出口）。所有网络探针目标均需使用非回环 IP 地址。
                可用接口：`ctx.dns(server, domain, qtype="A", timeout_ms=1000)`、`ctx.tcp(host, port, timeout_ms=800)`、`ctx.http(url, timeout_ms=1500, insecure=False, tls_sha256="")`、`ctx.wan()`、`ctx.in_subnet(cidr)`、`ctx.members`、`ctx.fallback`。
                """)
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("Starlark 探测脚本")
        }
    }

    private var testSection: some View {
        Section("实时测试") {
            HStack {
                Button {
                    runDryTest()
                } label: {
                    if testing {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在经物理网卡探测…") }
                    } else {
                        Label("立即测试探针", systemImage: "play.circle")
                    }
                }
                .disabled(testing || !canSave)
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
        draft.mode = "rules"
        draft.defaultAuto = true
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
        draft.mode = "rules"
        draft.defaultAuto = true
        draft.fallback = fallback
        draft.rules = [SelectorAutoRuleDraft(
            name: "内网 / 校园 DNS",
            target: primary,
            probes: [SelectorAutoProbeDraft(kind: "dns", server: "10.0.0.53", domain: "intranet.campus.example")]
        )]
    }

    private func applyHomeHTTPSTemplate() {
        let primary = members.first(where: { $0.id == "direct" })?.id ?? members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        draft.mode = "rules"
        draft.defaultAuto = true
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
        draft.defaultAuto = true
        draft.fallback = fallback
        draft.script = SelectorAutoDraft.defaultScript(primary: primary, fallback: fallback)
    }

    private func applyPoolScriptTemplate() {
        let primary = members.first?.id ?? ""
        let fallback = defaultFallbackID(excluding: primary)
        draft.mode = "script"
        draft.defaultAuto = true
        draft.fallback = fallback
        draft.script = SelectorAutoDraft.defaultPoolScript(primary: primary, fallback: fallback)
    }
}
