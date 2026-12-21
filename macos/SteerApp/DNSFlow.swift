// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct DNSPathKey: Hashable, Identifiable {
    let profile, route: String
    var id: String { profile + ":" + route }
    var tag: String { "steer-dns-" + profile + "-via-" + route }
}

struct DNSGroupDraft: Equatable {
    let key: DNSPathKey
    var members: [String]
    var strategy = "manual"
    var cache = ""
    var exit = ""
    var node = ""
    var family = ""
    var ttl = 0
    var timeout = 0

    init(key: DNSPathKey, exit: String = "") {
        self.key = key
        members = [key.profile]
        self.exit = exit
    }
    init?(_ json: JSONValue) {
        guard let o = json.objectValue, let p = o["profile"]?.stringValue, let r = o["route"]?.stringValue else { return nil }
        key = .init(profile: p, route: r)
        members = o["members"]?.arrayValue?.compactMap(\.stringValue) ?? []
        strategy = o["strategy"]?.stringValue ?? "manual"
        cache = o["cache"]?.stringValue ?? ""
        exit = o["exit"]?.stringValue ?? ""
        node = o["node"]?.stringValue ?? ""
        family = o["family"]?.stringValue ?? ""
        ttl = Int(exactly: o["ttl"]?.numberValue ?? 0) ?? 0
        timeout = Int(exactly: o["timeout_ms"]?.numberValue ?? 0) ?? 0
    }
    var json: JSONValue {
        var obj: [String: JSONValue] = [
            "profile": .string(key.profile), "route": .string(key.route),
            "members": .array(members.map(JSONValue.string)), "strategy": .string(strategy)
        ]
        for (k, value) in [("cache", cache), ("exit", exit), ("node", node), ("family", family)] where !value.isEmpty {
            obj[k] = .string(value)
        }
        if ttl != 0 { obj["ttl"] = .number(Double(ttl)) }
        if timeout != 0 { obj["timeout_ms"] = .number(Double(timeout)) }
        return .object(obj)
    }
    mutating func remove(_ id: String) {
        members.removeAll { $0 == id }
        if members.count < 2 { strategy = "manual" }
    }
    var outlet: String { exit.isEmpty ? key.route : exit }
    var activeMembers: [String] { strategy == "manual" ? Array(members.prefix(1)) : members }
}

extension AppModel {
    var dnsLocalGroups: [DNSGroupDraft] {
        (draftValue(in: "main", key: "dns_groups")?.arrayValue ?? []).compactMap(DNSGroupDraft.init)
    }
    func updateDNSGroup(_ key: DNSPathKey, value: DNSGroupDraft?) {
        guard value == nil || value?.key == key else { return }
        var records = draftValue(in: "main", key: "dns_groups")?.arrayValue ?? []
        let pos = records.firstIndex { DNSGroupDraft($0)?.key == key } ?? records.count
        records.removeAll { DNSGroupDraft($0)?.key == key }
        if let value { records.insert(value.json, at: min(pos, records.count)) }
        setDraftValue(in: "main", key: "dns_groups", value: records.isEmpty ? nil : .array(records))
    }
    var dnsPathKeys: [DNSPathKey] {
        var seen = Set<DNSPathKey>()
        let routes = Set(draftItems(for: "routes").filter { $0.enabled && $0.kind != "block" }.map(\.identifier))
        return draftItems(for: "rules").compactMap { item in
            guard item.enabled, let o = draftItemObject(for: "rules", at: item.index),
                  let profile = o["dns_profile"]?.stringValue, let route = o["route"]?.stringValue,
                  routes.contains(route) else { return nil }
            let path = DNSPathKey(profile: profile, route: route)
            return seen.insert(path).inserted ? path : nil
        }
    }
    func dnsOutletTitle(_ id: String) -> String {
        guard let route = draftItems(for: "routes").first(where: { $0.identifier == id }) else { return id }
        return route.kind == "direct" ? "直连" : route.title
    }
    func dnsDefaultOutlet(_ profileID: String) -> String {
        if let item = draftItems(for: "dns_profiles").first(where: { $0.identifier == profileID }),
           let route = draftItemObject(for: "dns_profiles", at: item.index)?["query_route"]?.stringValue,
           !route.isEmpty {
            return route
        }
        return draftItems(for: "routes").first(where: { $0.enabled && $0.kind == "direct" })?.identifier ?? ""
    }
    func dnsAddress(_ id: String) -> String {
        guard let item = draftItems(for: "dns_profiles").first(where: { $0.identifier == id }),
              let obj = draftItemObject(for: "dns_profiles", at: item.index) else { return "缺少 " + id }
        let type = ["https": "DoH", "tls": "DoT", "quic": "DoQ", "h3": "DoH3"][item.kind] ?? item.kind.uppercased()
        let server = obj["server"]?.stringValue ?? "—"
        let port = Int(exactly: obj["server_port"]?.numberValue ?? 0) ?? 0
        let literal = server.contains(":") ? "[\(server)]" : server
        return type + " · " + literal + (port > 0 ? ":\(port)" : "")
    }
}

// Project the ordered, redacted sing-box preview instead of interpreting draft predicates a second time.
struct DNSFlowStep: Identifiable {
    let start: Int
    var end: Int
    let key: DNSPathKey?
    let title: String
    var subtitle: String
    var domains: [String]
    var sample: String? { domains.first }
    let category: String
    var id: String { "\(start):\(key?.id ?? category)" }
    var position: String { start == 0 ? "默认" : (start == end ? "#\(start)" : "#\(start)–\(end)") }
    var jsonPath: String { start == 0 ? "dns.final" : "dns.rules[\(start - 1)]" + (end == start ? "" : " … [\(end - 1)]") }
    var isKernelGenerated: Bool { ["bootstrap", "local", "predefined"].contains(category) }

    static func steps(dns: [String: JSONValue], keys: [DNSPathKey]) -> [Self] {
        let raw = dns["rules"]?.arrayValue ?? []
        let final = dns["final"]?.stringValue ?? ""
        let sorted = keys.sorted { $0.tag.count > $1.tag.count }
        func path(_ server: String) -> DNSPathKey? {
            sorted.first { server == $0.tag || server.hasPrefix($0.tag + "-pool-") }
        }
        func strings(_ object: [String: JSONValue], _ field: String) -> [String] {
            let current = object[field]?.arrayValue?.compactMap(\.stringValue) ?? object[field]?.stringValue.map { [$0] } ?? []
            return current + (object["rules"]?.arrayValue ?? []).flatMap { strings($0.objectValue ?? [:], field) }
        }
        var rows: [Self] = []
        var i = 0
        var projectedFinal = false
        while i < raw.count {
            let index = i, obj = raw[i].objectValue ?? [:]
            let server = obj["server"]?.stringValue ?? ""
            let action = obj["action"]?.stringValue ?? "route"
            let key = path(server)
            i += 1
            if action == "evaluate", key != nil {
                while i < raw.count {
                    let next = raw[i].objectValue ?? [:]
                    let op = next["action"]?.stringValue
                    if op == "respond" || (op == "evaluate" && path(next["server"]?.stringValue ?? "") == key) {
                        i += 1
                    } else {
                        if op == "predefined" && next["rcode"]?.stringValue == "SERVFAIL" { i += 1 }
                        break
                    }
                }
            }
            let exact = strings(obj, "domain")
            // Each static host gets both A and AAAA rules. One side may be NODATA.
            if action == "predefined", exact.count == 1, strings(obj, "query_type") == ["A"],
               i < raw.count, let pair = raw[i].objectValue,
               pair["action"]?.stringValue == "predefined", strings(pair, "domain") == exact,
               strings(pair, "query_type") == ["AAAA"], obj["answer"] != nil || pair["answer"] != nil {
                i += 1
                if rows.last?.category == "hosts" {
                    let last = rows.count - 1
                    rows[last].end = i
                    rows[last].domains.append(exact[0])
                    rows[last].subtitle = "\(rows[last].domains.count) 个域名 · A / AAAA"
                } else {
                    rows.append(.init(start: index + 1, end: i, key: nil, title: "静态映射",
                                      subtitle: "1 个域名 · A / AAAA", domains: exact, category: "hosts"))
                }
                continue
            }
            var values = exact + strings(obj, "domain_suffix").map { "*." + $0 }
            values += strings(obj, "domain_keyword") + strings(obj, "domain_regex")
            values += strings(obj, "rule_set").map { $0.replacingOccurrences(of: "steer-geosite-", with: "geosite:") }
            let fallback = i == raw.count && server == final && key != nil && (obj["tag"]?.stringValue == "default-0" ||
                Set(obj.keys).isSubset(of: ["action", "server", "timeout", "disable_cache", "disable_optimistic_cache", "rewrite_ttl"]))
            if fallback { projectedFinal = true }
            let label: String
            let category: String
            if server == "steer-dns-local-dhcp" { label = "本机网络"; category = "local" }
            else if server == "steer-dns-bootstrap" { label = "引导解析"; category = "bootstrap" }
            else if action == "reject" { label = "拒绝查询"; category = "reject" }
            else if action == "predefined" {
                if obj["answer"] != nil { label = "静态映射"; category = "hosts" }
                else {
                    let kinds = strings(obj, "query_type")
                    label = kinds.isEmpty ? "本地应答" : kinds.joined(separator: " / ") + " · 本地应答"
                    category = "predefined"
                }
            } else {
                label = fallback ? "其余域名" : (values.first ?? "条件分流")
                category = "group"
            }
            let details = (category == "predefined" ? [] : strings(obj, "query_type")) + (category == "group" && !fallback ? Array(values.dropFirst()) : values)
            let sub = fallback ? "默认规则" : details.prefix(2).joined(separator: "、") + (details.count > 2 ? " 等 \(details.count) 项" : "")
            if category == "bootstrap", rows.last?.category == category {
                rows[rows.count - 1].domains += exact
                rows[rows.count - 1].end = i
            } else {
                rows.append(.init(start: index + 1, end: i, key: key, title: label, subtitle: sub, domains: exact, category: category))
            }
        }
        if let key = path(final), !projectedFinal {
            rows.append(.init(start: 0, end: 0, key: key, title: "其余域名", subtitle: "默认规则", domains: [], category: "group"))
        }
        return rows
    }
}


extension DNSFlowStep {
    func excerpt(_ dns: [String: JSONValue]) -> String {
        let rules = dns["rules"]?.arrayValue ?? []
        let slice = start > 0 ? Array(rules.dropFirst(start - 1).prefix(end - start + 1)) : []
        var selected: [String: JSONValue] = [:]
        var refs = Set(slice.compactMap { $0.objectValue?["server"]?.stringValue })
        if start == 0 || (title == "其余域名" && end == rules.count) {
            selected["final"] = dns["final"]
            if let final = dns["final"]?.stringValue { refs.insert(final) }
        }
        if !slice.isEmpty { selected["rules"] = .array(slice) }
        let servers = (dns["servers"]?.arrayValue ?? []).filter { refs.contains($0.objectValue?["tag"]?.stringValue ?? "") }
        if !servers.isEmpty { selected["servers"] = .array(servers) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(selected), as: UTF8.self)) ?? ""
    }
}

struct DNSFlowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var navigation: AppNavigationState
    @State private var dns: [String: JSONValue] = [:]
    @State private var steps: [DNSFlowStep] = []
    @State private var selection: String?
    @State private var fetching = true
    @State private var failed = false
    @State private var showSettings = false
    @State private var showKernelRules = false
    private struct Revision: Equatable {
        let text: String
        let nodes: SubscriptionNodeInventory
    }
    private var visibleSteps: [DNSFlowStep] { showKernelRules ? steps : steps.filter { !$0.isKernelGenerated } }
    private var selected: DNSFlowStep? { visibleSteps.first { $0.id == selection } ?? visibleSteps.first }
    private func diagnose(_ domain: String) {
        var input = DomainInput()
        input.text = domain
        model.openDomainDiagnosis(input)
    }

    private func heading(_ row: DNSFlowStep) -> String {
        if let key = row.key, row.domains.count > 1 {
            return model.dnsOutletTitle(key.route) + " · \(row.domains.count) 个域名"
        }
        return row.title
    }

    private var bootstrap: String {
        model.draftValue(in: "bootstrap", key: "server")?.stringValue ?? "默认"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button { showSettings = true } label: {
                    Label("缓存 · \(model.draftDNSCacheCapacityLabel)　引导 · \(bootstrap)", systemImage: "slider.horizontal.3")
                        .lineLimit(1).truncationMode(.middle)
                }
                .popover(isPresented: $showSettings) {
                    ConfigurationFormView(model: model, section: .dns).frame(width: 460, height: 430)
                }
                Spacer()
                if fetching { ProgressView().controlSize(.small) }
                Text(model.isDirty ? "工作副本 · 未保存" : "工作副本").font(.caption).foregroundStyle(.secondary)
                Toggle("显示内核规则", isOn: $showKernelRules).toggleStyle(.switch).controlSize(.small)
                Button("编辑规则") { model.navigateToDestination("rules") }
            }
            if failed { errorView }
            if let row = selected {
                GeometryReader { proxy in
                    HStack(alignment: .top, spacing: 12) {
                        chain(row).frame(width: min(310, max(186, proxy.size.width * 0.315)))
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(heading(row)).font(.title3.bold()).lineLimit(2).textSelection(.enabled)
                                    Spacer()
                                    if row.domains.count > 1 && row.domains.count <= 80 {
                                        Menu("诊断域名") {
                                            ForEach(Array(row.domains.enumerated()), id: \.offset) { _, host in
                                                Button(host) { diagnose(host) }
                                            }
                                            Divider()
                                            Button("输入其他域名…") { diagnose("") }
                                        }.fixedSize().disabled(failed)
                                    } else {
                                        Button("诊断域名") { diagnose(row.sample ?? "") }.disabled(failed)
                                    }
                                }
                                if row.domains.count > 1 && row.key != nil {
                                    DisclosureGroup(row.domains.prefix(2).joined(separator: "、") + " 等") {
                                        Text(row.domains.joined(separator: "、")).textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }.font(.callout).foregroundStyle(.secondary).id(row.id)
                                } else if !row.subtitle.isEmpty {
                                    Text(row.subtitle).font(.callout).foregroundStyle(.secondary)
                                }
                                if let key = row.key, model.dnsPathKeys.contains(key) {
                                    DNSGroupEditor(model: model, key: key, references: steps.filter { $0.key == key }.count)
                                        .id(key)
                                } else {
                                    systemAction(row)
                                }
                                if !failed && !fetching {
                                    DNSRuleExcerpt(row: row, dns: dns).id(row.id)
                                }
                            }
                            .padding(.trailing, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else if !fetching && !failed {
                Text("未找到 DNS 路径，请检查启用的分流规则。").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .onAppear { model.refreshNextExits() }
        .onChange(of: selection) { value in navigation.dnsFlowSelection = value }
        .onChange(of: showKernelRules) { _ in selection = preferredSelection(in: steps) }
        .task(id: Revision(text: model.rawJSON, nodes: model.subscriptionNodeInventory)) {
            fetching = true
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let doc = try await model.inspectConfiguration(loaded: false)
                try Task.checkCancellation()
                guard let config = doc.configuration["dns"]?.objectValue else { throw CancellationError() }
                let next = DNSFlowStep.steps(dns: config, keys: model.dnsPathKeys)
                selection = preferredSelection(in: next)
                dns = config
                steps = next
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            fetching = false
        }
    }

    private func preferredSelection(in next: [DNSFlowStep]) -> String? {
        let displayed = showKernelRules ? next : next.filter { !$0.isKernelGenerated }
        if let old = selected, let found = displayed.first(where: {
            $0.key == old.key && $0.title == old.title && $0.subtitle == old.subtitle
        }) { return found.id }
        if let remembered = navigation.dnsFlowSelection, displayed.contains(where: { $0.id == remembered }) { return remembered }
        if let named = displayed.first(where: { $0.key != nil && $0.sample != nil }) { return named.id }
        return displayed.first(where: { $0.key != nil })?.id ?? displayed.first?.id
    }

    private func chain(_ current: DNSFlowStep) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("按顺序匹配").font(.headline)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(Array(visibleSteps.enumerated()), id: \.element.id) { index, step in
                            if index != 0 {
                                Image(systemName: "arrow.down").font(.caption2).foregroundStyle(.secondary)
                            }
                            Button { selection = step.id } label: {
                                HStack(spacing: 5) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(step.position).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        Text(heading(step)).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                        if let key = step.key {
                                            Text(step.domains.count > 1 ? (step.sample ?? "") + " 等" : model.dnsOutletTitle(key.route))
                                                .foregroundStyle(.secondary).font(.caption).lineLimit(1)
                                        } else if !step.subtitle.isEmpty {
                                            Text(step.subtitle).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 2)
                                    if current.id == step.id { Image(systemName: "arrow.right").foregroundStyle(Color.accentColor) }
                                }
                                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(current.id == step.id ? Color.accentColor.opacity(0.13) : Color.secondary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(step.id)
                        }
                    }.padding(.trailing, 4)
                }
                .onAppear { scroll.scrollTo(current.id, anchor: .center) }
                .onChange(of: steps.map(\.id)) { _ in scroll.scrollTo(current.id) }
            }
        }
    }

    @ViewBuilder private func systemAction(_ row: DNSFlowStep) -> some View {
        switch row.category {
        case "hosts":
            Text("内核从静态记录直接返回结果，无需外发查询。")
            Button("查看静态映射") { navigation.dnsSubTab = .hosts }
        case "bootstrap":
            Text("通过直连的引导 DNS 解析服务器地址，避免建立代理前循环依赖。")
            Button("设置引导 DNS") { navigation.dnsSubTab = .bootstrap }
        case "reject": Text("命中时拒绝查询，不会转交给上游。")
        case "local": Text("匹配本机网络的查询使用本地解析器。")
        case "predefined": Text("内核按规则直接应答，不发送上游查询。")
        default: Text("自动生成的 DNS 规则。展开最终配置查看条件和处理方式。")
        }
    }

    private var errorView: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(steps.isEmpty ? "无法生成分流图，请检查工作副本。" : "工作副本无效，左侧暂时保留上次的规则。请检查参数。", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            HStack {
                Button("查看配置详情") { model.navigateToDestination("configuration") }
                if !model.dnsLocalGroups.isEmpty {
                    Menu("移除本地设置") {
                        ForEach(model.dnsLocalGroups, id: \.key) { item in
                            Button(model.dnsAddress(item.key.profile) + " · " + model.dnsOutletTitle(item.key.route)) {
                                model.updateDNSGroup(item.key, value: nil)
                            }
                        }
                    }.fixedSize().disabled(!model.canEditDraft)
                }
            }
        }
    }
}

private struct DNSRuleExcerpt: View {
    let row: DNSFlowStep
    let dns: [String: JSONValue]
    @State private var open = false
    var body: some View {
        DisclosureGroup(row.jsonPath + " · 最终配置", isExpanded: $open) {
            if open {
                Text(row.excerpt(dns)).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
    }
}


private struct DNSGroupEditor: View {
    @ObservedObject var model: AppModel
    private var regions = IPRegionDisplay()
    let key: DNSPathKey
    let references: Int
    @State private var showOptions = false
    @State private var candidate: String?
    private var custom: DNSGroupDraft? { model.dnsLocalGroups.first { $0.key == key } }
    private var group: DNSGroupDraft { custom ?? DNSGroupDraft(key: key, exit: model.dnsDefaultOutlet(key.profile)) }
    private var profiles: [DraftItem] { model.draftItems(for: "dns_profiles").filter(\.enabled) }
    private var routes: [DraftItem] { model.draftItems(for: "routes").filter { $0.enabled && $0.kind != "block" } }
    private var origin: String {
        guard let p = profiles.first(where: { $0.identifier == key.profile }) else { return "上游已失效" }
        return model.policySourceLabel(p) ?? "本机配置"
    }

    private func commit(_ value: DNSGroupDraft) {
        guard model.canEditDraft, model.dnsPathKeys.contains(key) else { return }
        model.updateDNSGroup(key, value: value)
    }

    private func field<T: Equatable>(_ path: WritableKeyPath<DNSGroupDraft,T>) -> Binding<T> {
        Binding(get: { group[keyPath: path] }, set: { newValue in
            var g = group
            guard g[keyPath: path] != newValue else { return }
            g[keyPath: path] = newValue
            commit(g)
        })
    }

    var body: some View {
        let value = group
        let addresses: Set<String> = regions.enabled ? Set(profiles.compactMap(\.serverIP)) : []
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(origin + (custom == nil ? " · 独立查询出口" : " + 本地修改")).lineLimit(1)
                if references > 1 { Text("· \(references) 处共用").help("修改会影响使用同一 DNS 配置与业务出口的全部规则。") }
                Spacer()
                if custom != nil {
                    Button("恢复原设置") { model.updateDNSGroup(key, value: nil) }
                        .disabled(!model.canEditDraft)
                }
            }.font(.caption).foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("解析组", systemImage: "server.rack").font(.headline)
                        Spacer()
                        Picker("策略", selection: field(\.strategy)) {
                            Text("手动选择").tag("manual")
                            Text("主备切换").tag("fallback").disabled(value.members.count < 2)
                            Text("最快合格应答").tag("race").disabled(value.members.count < 2)
                        }.fixedSize()
                    }
                    ForEach(value.members, id: \.self) { id in
                        member(id, in: value)
                    }
                    HStack {
                        Menu("添加上游") {
                            ForEach(profiles.filter { !value.members.contains($0.identifier) }) { item in
                                Button {
                                    candidate = item.identifier
                                } label: {
                                    let prefix = item.serverIP.flatMap { regions[$0] }.map { $0.marker + " " } ?? ""
                                    Text(prefix + model.dnsAddress(item.identifier) + " · " + item.title)
                                }
                            }
                        }.fixedSize().disabled(value.members.count >= 8 || profiles.allSatisfy { value.members.contains($0.identifier) })
                        Button("管理服务器") { model.navigation.dnsSubTab = .profiles }.buttonStyle(.link)
                    }
                    Text(value.members.count < 2 ? "仅查询这台服务器。添加第二台后可以启用主备或并行。" :
                         value.strategy == "race" ? "所有成员都会收到查询，采用首个合格应答。整组失败时停止。" :
                         value.strategy == "fallback" ? "从上到下尝试。有效的域名不存在应答不会触发备用查询。" :
                            "仅使用勾选的服务器，其他成员不会收到查询。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    DisclosureGroup("缓存与查询参数", isExpanded: $showOptions) {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("缓存", selection: field(\.cache)) {
                                Text("继承全局").tag("")
                                Text("仅使用未过期结果").tag("fresh")
                                Text("不读写缓存").tag("off")
                            }
                            Picker("查询类型", selection: field(\.family)) {
                                Text("A 与 AAAA").tag("")
                                Text("仅 IPv4 · 屏蔽 AAAA").tag("ipv4")
                                Text("仅 IPv6 · 屏蔽 A").tag("ipv6")
                            }
                            HStack {
                                Text("TTL（秒）")
                                TextField("0", value: field(\.ttl), format: .number.grouping(.never))
                                Text("超时（毫秒）")
                                TextField("0", value: field(\.timeout), format: .number.grouping(.never))
                            }.textFieldStyle(.roundedBorder)
                            if !(0...86400).contains(value.ttl) || (value.timeout != 0 && !(100...30000).contains(value.timeout)) {
                                Text("数值超出范围，修正后才能保存。").foregroundStyle(.orange)
                            }
                            Text("0 沿用默认。TTL 可设 1–86400 秒，每台上游超时可设 100–30000 毫秒。")
                                .foregroundStyle(.secondary).font(.caption)
                        }.padding(.top, 6)
                    }
                }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
            }.disabled(!model.canEditDraft)
            Image(systemName: "arrow.down").foregroundStyle(.secondary).padding(.leading, 22)
            GroupBox {
                VStack(alignment: .leading, spacing: 9) {
                    Label("DNS 查询出口", systemImage: "arrow.triangle.branch").font(.headline)
                    Picker("查询出口", selection: Binding(get: { group.exit }, set: { exit in
                        var g = group
                        g.exit = exit
                        g.node = ""
                        commit(g)
                    })) {
                        Text("跟随业务 · " + model.dnsOutletTitle(key.route)).tag("")
                        Divider()
                        ForEach(routes) { route in
                            Text(model.dnsOutletTitle(route.identifier) + (route.kind == "wireguard" ? " · WireGuard" : "")).tag(route.identifier)
                        }
                    }.labelsHidden().disabled(!model.canEditDraft)
                    if let route = routes.first(where: { $0.identifier == value.exit && $0.kind == "single" }),
                       let object = model.draftItemObject(for: "routes", at: route.index),
                       RouteNodePool.primaryNodeIDs(in: object).count > 1 {
                        Picker("指定节点", selection: field(\.node)) {
                            Text("跟随组内选择").tag("")
                            ForEach(RouteNodePool.primaryNodeIDs(in: object), id: \.self) { id in
                                Text(model.nodeItems.first(where: { $0.identifier == id })?.title ?? id).tag(id)
                            }
                        }.disabled(!model.canEditDraft)
                    }
                    if !value.node.isEmpty {
                        Text("仅 DNS 固定使用该节点。业务仍走「\(model.dnsOutletTitle(key.route))」。")
                    } else if value.exit.isEmpty {
                        Text("已显式跟随业务出口。切换业务组时，DNS 查询会一起切换。")
                    } else if value.outlet != key.route {
                        Text("仅 DNS 走「\(model.dnsOutletTitle(value.outlet))」，业务仍走「\(model.dnsOutletTitle(key.route))」。")
                    } else {
                        Text("DNS 独立保存为「\(model.dnsOutletTitle(value.outlet))」。当前虽与业务相同，但不会自动跟随业务变更。")
                    }
                    if value.node.isEmpty && value.outlet != key.route {
                        DNSBusinessSelection(model: model, routeID: value.outlet, dnsOnly: true)
                    }
                    if value.activeMembers.contains(where: { id in
                        guard let item = profiles.first(where: { $0.identifier == id }),
                              let host = model.draftItemObject(for: "dns_profiles", at: item.index)?["server"]?.stringValue else { return false }
                        return !host.contains(":") && host.contains(where: \.isLetter)
                    }) {
                        Text("解析器自身的主机名仍由引导 DNS 直连解析。").foregroundStyle(.secondary)
                    }
                    DNSBusinessSelection(model: model, routeID: key.route)
                }.font(.callout).padding(6).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: regions.revisionKey(addresses)) { await regions.load(addresses) }
        .confirmationDialog("允许把该解析路径的域名发给新增上游？", isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }), titleVisibility: .visible, presenting: candidate) { id in
            Button("加入解析组") {
                guard profiles.contains(where: { $0.identifier == id }), !group.members.contains(id), group.members.count < 8 else { return }
                var g = group
                g.members.append(id)
                commit(g)
            }
            Button("取消", role: .cancel) {}
        } message: { id in
            Text("\(model.dnsAddress(id))。此设置影响本组的全部规则。内网域名应只交给可信的内部解析器。")
        }
    }

    private func member(_ id: String, in g: DNSGroupDraft) -> some View {
        let first = g.members.first == id
        let index = g.members.firstIndex(of: id) ?? 0
        return HStack(spacing: 9) {
            Button {
                var v = group
                guard let i = v.members.firstIndex(of: id) else { return }
                v.members.remove(at: i)
                v.members.insert(id, at: 0)
                commit(v)
            } label: {
                Image(systemName: g.strategy == "race" || first ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(g.strategy == "race" || first ? Color.accentColor : .secondary)
            }.buttonStyle(.plain).disabled(first || g.strategy == "race").help("设为首选解析器")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if let ip = profiles.first(where: { $0.identifier == id })?.serverIP { regions.badge(ip) }
                    Text(model.dnsAddress(id)).fontWeight(.medium).textSelection(.enabled)
                }
                Text(profiles.first(where: { $0.identifier == id })?.title ?? id).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(g.strategy == "race" ? "并行" : first ? "首选" : g.strategy == "manual" ? "未选" : "备用 \(index)")
                .font(.caption).foregroundStyle(.secondary)
            if g.strategy == "fallback" && index > 0 {
                Button {
                    var v = group
                    guard let i = v.members.firstIndex(of: id), i > 0 else { return }
                    v.members.swapAt(i - 1, i)
                    commit(v)
                } label: { Image(systemName: "arrow.up") }.help("提高优先级")
            }
            if g.members.count > 1 {
                Button {
                    var v = group
                    guard v.members.count > 1 else { return }
                    v.remove(id)
                    commit(v)
                } label: { Image(systemName: "minus.circle") }.help("移出组，保留服务器")
            }
        }.buttonStyle(.borderless)
    }
}

private struct DNSBusinessSelection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var monitor = TelemetryMonitor.shared
    let routeID: String
    var dnsOnly = false

    var body: some View {
        let offline = !model.isRunning
        let group = model.routingGraph.groups.first { $0.id == "steer-route-" + routeID }
        if let group, group.selector != nil {
            HStack {
                Text((dnsOnly ? "查询出口组 · " : "业务出口组 · ") + model.dnsOutletTitle(routeID)).fontWeight(.medium)
                Spacer()
                let current = model.isDirty ? nil : group.displayedChoice(model, monitor)
                let title = group.choices.first(where: { $0.id == current })?.title ?? "待确认"
                let prefix = offline ? (group.preselected(model) == nil ? "默认 · " : "下次 · ") : "当前 · "
                Menu(model.isDirty ? "保存后可切换" : prefix + title) {
                    ForEach(group.choices) { choice in
                        Button {
                            group.pick(choice.id, offline: offline, model: model, monitor: monitor)
                        } label: {
                            if current == choice.id { Label(choice.title, systemImage: "checkmark") }
                            else { Text(choice.title) }
                        }.disabled(!choice.enabled)
                    }
                }.fixedSize().disabled(!group.canChoose(model, monitor))
                    .help("这里切换整个出口组，会影响共用它的所有业务和查询。")
            }.font(.callout)
        }
    }
}
