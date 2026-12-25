// SPDX-License-Identifier: GPL-3.0-or-later

import Network
import SwiftUI

struct DomainInput: Equatable, Sendable {
    var text = ""
    var port = "443"
    var network = "tcp"
    var querySystem = false

    init() {}
    init?(connection: LiveConnectionItem) {
        text = connection.host.isEmpty ? connection.destinationIP : connection.host
        port = connection.destinationPort
        network = connection.network.lowercased()
        guard validHost, portNumber != nil, ["tcp", "udp"].contains(network) else { return nil }
    }

    static func canonicalIP(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 47, !trimmed.contains("%") else { return nil }
        let bracketed = trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
        let inner = bracketed ? String(trimmed.dropFirst().dropLast()) : trimmed
        if inner.contains(":") {
            // Reject dotted-quad tails with leading zeros (e.g. ::ffff:1.2.3.04) to match Go's netip.ParseAddr.
            if let lastColon = inner.lastIndex(of: ":") {
                let tail = String(inner[inner.index(after: lastColon)...])
                if tail.contains("."), IPRegion.literal(tail) == nil { return nil }
            }
            guard let v6 = IPv6Address(inner) else { return nil }
            let bytes = Array(v6.rawValue)
            // Unmap ::ffff:a.b.c.d to IPv4 to match Go's netip.Addr.Unmap().
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
                return "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
            }
            // Format strictly per RFC 5952 hex (matching Go's netip.Addr.String(), including ::/96).
            let groups = (0..<8).map { (UInt16(bytes[$0 * 2]) << 8) | UInt16(bytes[$0 * 2 + 1]) }
            var bestStart = -1, bestLen = 0
            var runStart = -1, runLen = 0
            for i in 0..<8 {
                if groups[i] == 0 {
                    if runStart < 0 { runStart = i }
                    runLen += 1
                    if runLen > bestLen { bestStart = runStart; bestLen = runLen }
                } else {
                    runStart = -1; runLen = 0
                }
            }
            if bestLen < 2 { bestStart = -1; bestLen = 0 }
            var out = ""
            var i = 0
            while i < 8 {
                if i == bestStart {
                    out += "::"
                    i += bestLen
                    continue
                }
                if !out.isEmpty && !out.hasSuffix(":") { out += ":" }
                out += String(groups[i], radix: 16)
                i += 1
            }
            return out
        }
        guard !bracketed else { return nil }
        return IPRegion.literal(inner)
    }

    var ipLiteral: String? { Self.canonicalIP(text) }
    var isIP: Bool { ipLiteral != nil }

    var host: String {
        if let ip = ipLiteral { return ip }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    var portNumber: UInt16? {
        guard let number = UInt16(port), number > 0 else { return nil }
        return number
    }
    var validDomain: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return name.utf8.count <= 1024 && labels.count >= 2 && name.contains(where: \.isLetter)
            && labels.allSatisfy { part in
                !part.isEmpty && part.first != "-" && part.last != "-"
                    && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
    }
    var validHost: Bool { isIP || validDomain }
}

struct DomainAnswer: Decodable, Sendable {
    struct Attempt: Decodable, Sendable {
        let server, state: String
        let milliseconds: Int
    }
    var ttl: Int?
    var attempts: [Attempt]?
    let type, state: String
    let addresses: [String]
    let milliseconds: Int
}

struct DomainDecision: Decodable, Sendable, Equatable {
    struct Step: Decodable, Sendable, Equatable {
        let tag, kind, choice: String
    }
    let index: Int
    let condition, action, server, resolver, uncertain: String
    let steps: [Step]?

    func path(dns: Bool) -> String {
        let section = dns ? "dns" : "route"
        return index > 0 ? "\(section).rules[\(index - 1)]" : "\(section).final"
    }

    var choice: String {
        let hints = steps?.compactMap { step -> String? in
            switch step.choice {
            case "pending": return "下次预选"
            case "default": return "配置默认"
            case "auto": return "连接后选优"
            case "live": return "查询时选择"
            case "unknown": return "选择未知"
            case "detour": return "含前置代理"
            default: return nil
            }
        } ?? []
        return hints.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: " · ")
    }
}

struct DomainReport: Decodable, Sendable {
    struct Route: Decodable, Sendable {
        let ip: String
        let decision: DomainDecision
    }
    let host: String
    let loaded: Bool
    let dns: [DomainDecision]
    var answers: [DomainAnswer]?
    let routes: [Route]

    var comparison: String? {
        guard loaded, let answers, let system = answers.first(where: { $0.type == "system" }),
              system.state == "OK" else { return nil }
        let core = answers.filter { $0.type != "system" }
        guard core.count == 2, core.allSatisfy({ ["OK", "无地址", "NXDOMAIN"].contains($0.state) }) else { return nil }
        guard Set(core.flatMap(\.addresses)) != Set(system.addresses) else { return nil }
        return "系统与内核返回的地址不同，可能与缓存、地址族或 DNS 分流有关。"
    }

    var isIPReport: Bool { DomainInput.canonicalIP(host) != nil }

    func matches(_ connection: LiveConnectionItem, input: DomainInput) -> Bool {
        guard loaded, connection.network.lowercased() == input.network,
              UInt16(connection.destinationPort) == input.portNumber else { return false }
        if isIPReport {
            if let dst = DomainInput.canonicalIP(connection.destinationIP), dst == host { return true }
            if let h = DomainInput.canonicalIP(connection.host), h == host { return true }
            return false
        }
        let name = connection.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name == host
    }

    struct RouteGroup {
        var addresses: [String]
        let decision: DomainDecision
        var ip: String { addresses.joined(separator: "、") }
    }

    // Keep each raw address available for annotation, but show the chain only once.
    var groupedRoutes: [RouteGroup] {
        var groups: [RouteGroup] = []
        for row in routes {
            if let i = groups.firstIndex(where: { $0.decision == row.decision }) {
                groups[i].addresses.append(row.ip)
            } else { groups.append(RouteGroup(addresses: [row.ip], decision: row.decision)) }
        }
        return groups
    }
}

struct DomainDiagnosisView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var monitor: TelemetryMonitor = .shared
    var isActive = true
    @State private var input = DomainInput()
    @State private var useDraft = false
    @State private var report: DomainReport?
    @State private var finished: Date?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @FocusState private var editingDomain: Bool
    var regions = IPRegionDisplay()

    private var regionAddresses: Set<String> {
        guard isActive, regions.enabled, let report else { return [] }
        var addresses = Set(report.answers?.flatMap(\.addresses) ?? [])
        addresses.formUnion(report.routes.map(\.ip))
        if report.loaded {
            addresses.formUnion(monitor.connections.lazy.filter { report.matches($0, input: input) }.prefix(8).map(\.regionIP))
        }
        addresses.remove("")
        return addresses
    }

    private var live: Bool { model.isRunning && !useDraft }
    private var busy: Bool { task != nil }
    private var canRun: Bool { input.validHost && input.portNumber != nil && !busy }
    private var useRawTags: Bool { live && (model.isDirty || model.overviewLifecycle.pendingApply) }

    var body: some View {
        let addresses = regionAddresses
        VStack(alignment: .leading, spacing: 14) {
            controls
            regions.warning
            Divider()
            if busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(live ? (input.isIP ? "正在按运行中的内核推演路由…" : "正在查询内核并推演路由…") : "正在分析工作副本…")
                    Button("取消") { reset() }.buttonStyle(.link)
                }
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if let report {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text(report.host).font(.headline.monospaced()).textSelection(.enabled)
                            Spacer()
                            if let finished { Text(finished, style: .time).foregroundStyle(.secondary) }
                            Text(valueLabel).font(.caption).foregroundStyle(.secondary)
                        }
                        if useRawTags {
                            Text("工作副本有待应用的变更，以下保留内核原始标签。").foregroundStyle(.orange)
                        }
                        results(report)
                    }.padding(.trailing, 6)
                }
            } else {
                VStack(spacing: 9) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text("查看域名或 IP 的解析与分流路径").font(.headline)
                    Text("输入完整域名或 IPv4 / IPv6 地址，也可以在「活跃连接」中选择「诊断此域名 / IP」。")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .task(id: regions.revisionKey(addresses)) { await regions.load(addresses) }
        .onAppear {
            if let prefill = model.navigation.domainPrefill {
                input = prefill
                model.navigation.domainPrefill = nil
            }
            editingDomain = isActive
        }
        .onChange(of: isActive) { editingDomain = $0 }
        .onDisappear { reset() }
        .onChange(of: input) { _ in reset() }
        .onChange(of: useDraft) { _ in reset() }
        .onChange(of: model.isRunning) { _ in reset(); useDraft = false; input.querySystem = false }
        .onChange(of: model.runtime.generationID) { _ in if live { reset() } }
        .onChange(of: model.rawJSON) { _ in if !live { reset() } }
        .onChange(of: model.nextExits) { _ in if !live { reset() } }
        .onChange(of: model.subscriptionNodeInventory) { _ in if !live { reset() } }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("域名诊断", systemImage: "network").font(.headline)
                Spacer()
                regions.toggle
                if model.isRunning {
                    Picker("配置来源", selection: $useDraft) {
                        Text("本次加载").tag(false)
                        Text("工作副本").tag(true)
                    }.pickerStyle(.segmented).frame(width: 200).labelsHidden()
                } else {
                    Text(model.isDirty ? "未连接 · 工作副本含未保存修改" : "未连接 · 工作副本")
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                TextField("域名或 IP，例如 example.org 或 1.1.1.1", text: $input.text)
                    .textFieldStyle(.roundedBorder).focused($editingDomain).onSubmit { run() }
                Picker("传输协议", selection: $input.network) {
                    Text("TCP").tag("tcp")
                    Text("UDP").tag("udp")
                }.labelsHidden().frame(width: 76)
                TextField("端口", text: $input.port).textFieldStyle(.roundedBorder)
                    .frame(width: 65).onSubmit { run() }.accessibilityLabel("目标端口")
                Button(report != nil ? "重新诊断" : (live ? "开始诊断" : "推演规则")) { run() }
                    .buttonStyle(.borderedProminent).disabled(!canRun)
            }.controlSize(.large)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Toggle("同时查询系统 DNS", isOn: $input.querySystem)
                    .toggleStyle(.checkbox)
                    .disabled(input.isIP)
                Text(helper).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var valueLabel: String {
        let isIP = report?.isIPReport ?? input.isIP
        if live { return isIP ? "内核实时路由推演" : "内核查询时的快照" }
        if isIP { return "离线路由推演" }
        return input.querySystem ? "工作副本与系统解析" : "离线推演"
    }

    private var helper: String {
        if !input.text.isEmpty && !input.validHost { return "请输入完整域名或 IPv4 / IPv6 地址，不含协议、路径或端口。" }
        if input.portNumber == nil { return "端口范围是 1–65535。" }
        if input.isIP { return "直接按目标 IP 匹配分流规则，不发送 DNS 查询。" }
        if input.querySystem { return "会将域名交给 macOS 当前的解析器，可能使用系统缓存。" }
        return live ? "通过运行中的 Steer 查询 A 和 AAAA，不访问目标网站。" : "仅本地推演，不发送 DNS 请求。勾选后可用系统返回的 IP 推演。"
    }

    private func reset() {
        task?.cancel()
        task = nil
        error = nil
        report = nil
        finished = nil
    }

    private func run() {
        guard isActive, canRun else { return }
        reset()
        let request = input
        let running = live
        task = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            do {
                let value = try await model.diagnose(request, live: running)
                guard !Task.isCancelled, request == input, running == live else { return }
                report = value
                finished = Date()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func results(_ value: DomainReport) -> some View {
        if let answers = value.answers, !answers.isEmpty {
            panel(value.loaded ? "解析结果" : "系统解析结果", icon: "list.bullet.rectangle") {
                ForEach(answers, id: \.type) { answer in
                    HStack(alignment: .firstTextBaseline) {
                        Text(answer.type == "system" ? "macOS" : "内核 " + answer.type)
                            .frame(width: 92, alignment: .leading).foregroundStyle(.secondary)
                        if answer.addresses.isEmpty {
                            Text(answer.state).foregroundStyle(answer.state == "无地址" ? Color.secondary : .orange)
                        } else {
                            Text(answer.addresses.map(regions.label).joined(separator: "、"))
                                .monospaced().textSelection(.enabled).help(regions.help(answer.addresses))
                        }
                        Spacer()
                        if let ttl = answer.ttl { Text("TTL \(ttl) s").monospacedDigit().foregroundStyle(.secondary) }
                        Text("\(answer.milliseconds) ms").monospacedDigit().foregroundStyle(.secondary)
                    }
                    if let attempts = answer.attempts {
                        ForEach(attempts.indices, id: \.self) { index in
                            let a = attempts[index]
                            Text("\(a.server)  ·  \(a.state)  ·  \(a.milliseconds) ms")
                                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    } else if answer.type != "system", answer.state == "OK",
                              let d = value.dns.dropFirst(answer.type == "AAAA" ? 1 : 0).first, ["evaluate", "route"].contains(d.action), d.server.hasPrefix("steer-dns-"), d.server.contains("-via-") {
                        Text("未观察到外发查询，可能命中了缓存。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let note = value.comparison {
                    Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
        }
        if value.dns.count >= 2 {
            panel("DNS 解析路径 · 推演", icon: "network") {
                if value.dns[0] == value.dns[1] {
                    decision(value.dns[0], label: "A / AAAA", dns: true)
                } else {
                    decision(value.dns[0], label: "A", dns: true)
                    Divider()
                    decision(value.dns[1], label: "AAAA", dns: true)
                }
            }
        }
        panel("业务连接 · 推演", icon: "arrow.triangle.branch") {
            let isIPReport = value.isIPReport
            Text(isIPReport
                 ? "TUN · \(input.network.uppercased()) / \(input.port)  ·  直接按目标 IP 匹配规则（若连接被嗅探出域名，结果可能不同）"
                 : "TUN · \(input.network.uppercased()) / \(input.port)  ·  假设连接进入隧道且已识别域名")
                .foregroundStyle(.secondary)
            ForEach(value.groupedRoutes, id: \.ip) { route in
                let label = route.addresses.map(regions.label).joined(separator: "、")
                decision(route.decision, label: label.isEmpty ? "仅按域名" : label, dns: false)
            }
            if value.routes.first?.ip == "" {
                Text("未使用目标 IP，地址规则可能改变最终出口。").foregroundStyle(.secondary).font(.callout)
            } else if !value.loaded && !isIPReport {
                Text("推演使用 macOS 返回的地址，连接 Steer 后解析结果可能不同。").foregroundStyle(.secondary).font(.callout)
            }
        }
        if !value.loaded {
            Text("预览优先使用下次预选，其次使用配置默认值。上次记忆、自动选优和远程规则集可能改变结果。")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            observations(value)
        }
    }

    private func panel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(title, systemImage: icon).font(.headline)
                content()
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
    }

    private func decision(_ d: DomainDecision, label: String, dns: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).monospaced().textSelection(.enabled)
                Spacer()
                Text(d.index > 0 ? "第 \(d.index) 条" : "默认规则").foregroundStyle(.secondary)
                    .help(d.path(dns: dns))
            }
            if !d.resolver.isEmpty {
                Text(d.resolver).monospaced().textSelection(.enabled).help(d.server)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(pathText(d, dns: dns)).fontWeight(.medium).foregroundStyle(Color.accentColor)
                    .textSelection(.enabled)
                if !d.choice.isEmpty { Text(d.choice).font(.caption).foregroundStyle(.secondary) }
            }
            if !d.uncertain.isEmpty {
                Label(d.uncertain, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
            DisclosureGroup("规则详情") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.path(dns: dns) + "  ·  " + d.action)
                    if !d.condition.isEmpty { Text(d.condition) }
                    if !d.server.isEmpty { Text(d.server) }
                    if let steps = d.steps { Text(steps.map(\.tag).joined(separator: " → ")) }
                }.font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.callout)
        }
    }

    private func pathText(_ d: DomainDecision, dns: Bool) -> String {
        if d.action == "reject" { return "拒绝" }
        if d.action == "predefined" { return "静态应答" }
        if d.action == "hijack-dns" { return "交给 DNS 模块处理" }
        guard let steps = d.steps, !steps.isEmpty else {
            if dns && d.resolver == "LOCAL" { return "本地解析器" }
            if dns && !d.resolver.isEmpty { return "直连" }
            return "出口未知"
        }
        var labels: [String] = []
        for step in steps {
            let name = step.kind == "direct" ? "直连" : display(step.tag)
            if labels.last != name { labels.append(name) }
        }
        return labels.joined(separator: " → ")
    }

    private func display(_ tag: String) -> String {
        useRawTags ? tag : model.displayName(forCompilerTag: tag)
    }

    private func observations(_ value: DomainReport) -> some View {
        let matches = monitor.connections.filter { value.matches($0, input: input) }
        return panel("活跃连接 · 实际观测", icon: "waveform.path.ecg") {
            if !monitor.available {
                Text("暂时无法读取连接记录。").foregroundStyle(.secondary)
            } else if matches.isEmpty {
                Text("没有匹配的活跃连接。访问该目标后，这里会自动更新。").foregroundStyle(.secondary)
            } else {
                ForEach(matches.prefix(8)) { c in
                    HStack {
                        regions.badge(c.regionIP)
                        Text(c.destinationIP.isEmpty ? c.targetDisplay : c.destinationIP).monospaced().textSelection(.enabled)
                    }
                    Text(c.chains.isEmpty ? "出口未知" : c.forwardChain.map(display).joined(separator: " → "))
                    Text(c.rule.isEmpty && c.rulePayload.isEmpty ? "命中规则未知" :
                            model.formatRuleDisplay(rule: c.rule, payload: c.rulePayload))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if matches.count > 8 { Text("显示前 8 条，共 \(matches.count) 条").foregroundStyle(.secondary) }
            }
        }
    }
}
