// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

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

    var targetDisplay: String {
        let base = host.isEmpty ? destinationIP : host
        return destinationPort.isEmpty ? base : "\(base):\(destinationPort)"
    }
}

struct TelemetryProxyInfo: Decodable, Hashable, Sendable {
    let name: String
    let type: String
    let now: String
    let all: [String]
    let delayMS: Int

    enum CodingKeys: String, CodingKey {
        case name, type, now, all
        case delayMS = "delay_ms"
    }

    init(
        name: String = "",
        type: String = "",
        now: String = "",
        all: [String] = [],
        delayMS: Int = 0
    ) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
        self.delayMS = delayMS
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        now = try container.decodeIfPresent(String.self, forKey: .now) ?? ""
        all = try container.decodeIfPresent([String].self, forKey: .all) ?? []
        delayMS = try container.decodeIfPresent(Int.self, forKey: .delayMS) ?? 0
    }
}

struct TelemetrySnapshot: Decodable, Sendable {
    let available: Bool
    let downloadTotal: UInt64
    let uploadTotal: UInt64
    let connections: [RawConnection]
    let proxies: [String: TelemetryProxyInfo]

    struct RawConnection: Decodable, Sendable {
        let id: String
        let host: String
        let destinationIP: String
        let destinationPort: String
        let sourceIP: String
        let network: String
        let rule: String
        let rulePayload: String
        let chains: [String]
        let upload: UInt64
        let download: UInt64
        let start: String

        enum CodingKeys: String, CodingKey {
            case id, host, network, rule, chains, upload, download, start
            case destinationIP = "destination_ip"
            case destinationPort = "destination_port"
            case sourceIP = "source_ip"
            case rulePayload = "rule_payload"
        }

        init(
            id: String,
            host: String = "",
            destinationIP: String = "",
            destinationPort: String = "",
            sourceIP: String = "",
            network: String = "",
            rule: String = "",
            rulePayload: String = "",
            chains: [String] = [],
            upload: UInt64 = 0,
            download: UInt64 = 0,
            start: String = ""
        ) {
            self.id = id
            self.host = host
            self.destinationIP = destinationIP
            self.destinationPort = destinationPort
            self.sourceIP = sourceIP
            self.network = network
            self.rule = rule
            self.rulePayload = rulePayload
            self.chains = chains
            self.upload = upload
            self.download = download
            self.start = start
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
            destinationIP = try container.decodeIfPresent(String.self, forKey: .destinationIP) ?? ""
            destinationPort = try container.decodeIfPresent(String.self, forKey: .destinationPort) ?? ""
            sourceIP = try container.decodeIfPresent(String.self, forKey: .sourceIP) ?? ""
            network = try container.decodeIfPresent(String.self, forKey: .network) ?? ""
            rule = try container.decodeIfPresent(String.self, forKey: .rule) ?? ""
            rulePayload = try container.decodeIfPresent(String.self, forKey: .rulePayload) ?? ""
            chains = try container.decodeIfPresent([String].self, forKey: .chains) ?? []
            upload = try container.decodeIfPresent(UInt64.self, forKey: .upload) ?? 0
            download = try container.decodeIfPresent(UInt64.self, forKey: .download) ?? 0
            start = try container.decodeIfPresent(String.self, forKey: .start) ?? ""
        }
    }

    enum CodingKeys: String, CodingKey {
        case available, connections, proxies
        case downloadTotal = "download_total"
        case uploadTotal = "upload_total"
    }

    init(
        available: Bool,
        downloadTotal: UInt64 = 0,
        uploadTotal: UInt64 = 0,
        connections: [RawConnection] = [],
        proxies: [String: TelemetryProxyInfo] = [:]
    ) {
        self.available = available
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.connections = connections
        self.proxies = proxies
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? false
        downloadTotal = try container.decodeIfPresent(UInt64.self, forKey: .downloadTotal) ?? 0
        uploadTotal = try container.decodeIfPresent(UInt64.self, forKey: .uploadTotal) ?? 0
        connections = try container.decodeIfPresent([RawConnection].self, forKey: .connections) ?? []
        proxies = try container.decodeIfPresent([String: TelemetryProxyInfo].self, forKey: .proxies) ?? [:]
    }
}

struct TelemetryBackendClient: Sendable {
    let fetchTelemetry: @Sendable () async throws -> TelemetrySnapshot
    let closeConnection: @Sendable (String?) async throws -> Void
    let selectProxy: @Sendable (String, String) async throws -> Void
    let testDelay: @Sendable (String?, String?) async throws -> [String: Int]

    init(
        fetchTelemetry: @escaping @Sendable () async throws -> TelemetrySnapshot,
        closeConnection: @escaping @Sendable (String?) async throws -> Void,
        selectProxy: @escaping @Sendable (String, String) async throws -> Void,
        testDelay: @escaping @Sendable (String?, String?) async throws -> [String: Int] = { _, _ in [:] }
    ) {
        self.fetchTelemetry = fetchTelemetry
        self.closeConnection = closeConnection
        self.selectProxy = selectProxy
        self.testDelay = testDelay
    }

    static let live = TelemetryBackendClient(
        fetchTelemetry: { try await HelperBackendClient.fetchTelemetry() },
        closeConnection: { try await HelperBackendClient.closeTelemetryConnection(id: $0) },
        selectProxy: { try await HelperBackendClient.selectTelemetryProxy(group: $0, target: $1) },
        testDelay: { try await HelperBackendClient.testTelemetryDelay(group: $0, target: $1) }
    )
}

@MainActor
final class TelemetryMonitor: ObservableObject {
    static let shared = TelemetryMonitor()

    @Published var available: Bool = false
    @Published var downloadTotal: UInt64 = 0
    @Published var uploadTotal: UInt64 = 0
    @Published var downRateBps: Double = 0
    @Published var upRateBps: Double = 0
    @Published var downHistoryKBps: [Double] = Array(repeating: 0, count: 30)
    @Published var upHistoryKBps: [Double] = Array(repeating: 0, count: 30)
    @Published var connections: [LiveConnectionItem] = []
    @Published var proxies: [String: TelemetryProxyInfo] = [:]
    @Published var isTestingDelay = false
    @Published var memberDelays: [String: Int] = [:]

    private var timer: Timer?
    private var prevDown: UInt64?
    private var prevUp: UInt64?
    private var prevPollTime: Date?
    private var pollSequence: UInt64 = 0
    private var isTimerPollInFlight = false
    private var activeSelectCount = 0
    private let client: TelemetryBackendClient

    init(client: TelemetryBackendClient = .live) {
        self.client = client
    }

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTimerPollInFlight, self.activeSelectCount == 0 else { return }
                self.poll(isTimerTick: true)
            }
        }
    }

    func poll() {
        poll(isTimerTick: false)
    }

    private func poll(isTimerTick: Bool) {
        pollSequence &+= 1
        let sequence = pollSequence
        if isTimerTick { isTimerPollInFlight = true }
        Task { [weak self] in
            guard let self else { return }
            defer {
                if isTimerTick { self.isTimerPollInFlight = false }
            }
            do {
                let snapshot = try await self.client.fetchTelemetry()
                guard sequence == self.pollSequence, self.activeSelectCount == 0 else { return }
                if snapshot.available {
                    self.apply(snapshot)
                } else {
                    self.resetUnavailableState()
                }
            } catch {
                guard sequence == self.pollSequence, self.activeSelectCount == 0 else { return }
                self.resetUnavailableState()
            }
        }
    }

    func resetUnavailableState() {
        available = false
        downRateBps = 0
        upRateBps = 0
        connections = []
        proxies = [:]
        memberDelays = [:]
        prevDown = nil
        prevUp = nil
        prevPollTime = nil
    }

    func delayMS(for tag: String) -> Int? {
        if let live = memberDelays[tag], live > 0 { return live }
        if let hist = proxies[tag]?.delayMS, hist > 0 { return hist }
        return nil
    }

    func testRouteDelays(groups: [String], targets: [String]) {
        let uniqueGroups = Array(Set(groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        let uniqueTargets = Array(Set(targets.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !isTestingDelay, !uniqueGroups.isEmpty || !uniqueTargets.isEmpty else { return }
        isTestingDelay = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isTestingDelay = false
                self.poll()
            }
            await withTaskGroup(of: [String: Int].self) { group in
                for g in uniqueGroups {
                    group.addTask {
                        (try? await self.client.testDelay(g, nil)) ?? [:]
                    }
                }
                for t in uniqueTargets {
                    group.addTask {
                        (try? await self.client.testDelay(nil, t)) ?? [:]
                    }
                }
                for await batch in group {
                    for (tag, ms) in batch where ms > 0 {
                        self.memberDelays[tag] = ms
                    }
                }
            }
        }
    }

    func closeConnection(id: String?) {
        Task { [weak self] in
            guard let self else { return }
            try? await self.client.closeConnection(id)
            self.poll()
        }
    }

    func selectProxy(group: String, target: String) {
        let cleanGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGroup.isEmpty, !cleanTarget.isEmpty else { return }

        pollSequence &+= 1
        if let existing = proxies[cleanGroup], existing.now != cleanTarget {
            proxies[cleanGroup] = TelemetryProxyInfo(
                name: existing.name,
                type: existing.type,
                now: cleanTarget,
                all: existing.all,
                delayMS: existing.delayMS
            )
        }
        activeSelectCount += 1
        Task { [weak self] in
            guard let self else { return }
            try? await self.client.selectProxy(cleanGroup, cleanTarget)
            self.activeSelectCount = max(0, self.activeSelectCount - 1)
            if self.activeSelectCount == 0 {
                self.poll()
            }
        }
    }

    private func apply(_ payload: TelemetrySnapshot) {
        if !available { available = true }
        let now = Date()
        let interval = prevPollTime.map { max(0.5, now.timeIntervalSince($0)) } ?? 2.0
        if let pd = prevDown, let pu = prevUp,
           payload.downloadTotal >= pd, payload.uploadTotal >= pu {
            downRateBps = Double(payload.downloadTotal - pd) / interval
            upRateBps = Double(payload.uploadTotal - pu) / interval
        } else {
            downRateBps = 0
            upRateBps = 0
        }
        prevDown = payload.downloadTotal
        prevUp = payload.uploadTotal
        prevPollTime = now
        if downloadTotal != payload.downloadTotal { downloadTotal = payload.downloadTotal }
        if uploadTotal != payload.uploadTotal { uploadTotal = payload.uploadTotal }
        if proxies != payload.proxies { proxies = payload.proxies }
        for (tag, info) in payload.proxies where info.delayMS > 0 {
            if memberDelays[tag] == nil {
                memberDelays[tag] = info.delayMS
            }
        }

        downHistoryKBps.removeFirst()
        downHistoryKBps.append(downRateBps / 1024.0)
        upHistoryKBps.removeFirst()
        upHistoryKBps.append(upRateBps / 1024.0)

        let nextConnections = payload.connections.map { raw in
            LiveConnectionItem(
                id: raw.id,
                host: raw.host,
                destinationIP: raw.destinationIP,
                destinationPort: raw.destinationPort,
                sourceIP: raw.sourceIP,
                network: raw.network.uppercased(),
                rule: raw.rule,
                rulePayload: raw.rulePayload,
                chains: raw.chains,
                download: raw.download,
                upload: raw.upload,
                start: raw.start
            )
        }
        if connections != nextConnections {
            connections = nextConnections
        }
    }
}

func formatSteerBytes(_ bytes: UInt64) -> String {
    let b = Double(bytes)
    if b >= 1_073_741_824 { return String(format: "%.2f GB", b / 1_073_741_824) }
    if b >= 1_048_576 { return String(format: "%.1f MB", b / 1_048_576) }
    if b >= 1024 { return String(format: "%.1f KB", b / 1024) }
    return "\(bytes) B"
}

func formatSteerRate(_ bps: Double) -> String {
    "\(formatSteerBytes(UInt64(max(0, bps))))/s"
}

struct ThroughputCanvasView: View {
    let downKBps: [Double]
    let upKBps: [Double]

    var body: some View {
        Canvas { ctx, size in
            let pad: CGFloat = 6
            let w = max(1, size.width - pad * 2)
            let h = max(1, size.height - pad * 2)

            // Subtle horizontal hairlines
            for i in 0...3 {
                let y = pad + (h / 3.0) * CGFloat(i)
                var grid = Path()
                grid.move(to: CGPoint(x: pad, y: y))
                grid.addLine(to: CGPoint(x: pad + w, y: y))
                ctx.stroke(grid, with: .color(.secondary.opacity(0.14)), lineWidth: 1)
            }

            let maxVal = max(64.0, (downKBps.max() ?? 0), (upKBps.max() ?? 0)) * 1.15
            drawSeries(ctx: ctx, values: downKBps, color: .accentColor, fillAlpha: 0.14, pad: pad, w: w, h: h, maxVal: maxVal)
            drawSeries(ctx: ctx, values: upKBps, color: .green, fillAlpha: 0.10, pad: pad, w: w, h: h, maxVal: maxVal)
        }
        .frame(height: 112)
    }

    private func drawSeries(ctx: GraphicsContext, values: [Double], color: Color, fillAlpha: Double, pad: CGFloat, w: CGFloat, h: CGFloat, maxVal: Double) {
        guard values.count >= 2 else { return }
        var line = Path()
        for (i, v) in values.enumerated() {
            let x = pad + (CGFloat(i) / CGFloat(values.count - 1)) * w
            let y = pad + h - CGFloat(v / maxVal) * h
            if i == 0 { line.move(to: CGPoint(x: x, y: y)) }
            else { line.addLine(to: CGPoint(x: x, y: y)) }
        }
        var fill = line
        fill.addLine(to: CGPoint(x: pad + w, y: pad + h))
        fill.addLine(to: CGPoint(x: pad, y: pad + h))
        fill.closeSubpath()
        ctx.fill(fill, with: .color(color.opacity(fillAlpha)))
        ctx.stroke(line, with: .color(color), lineWidth: 1.7)
    }
}

struct TelemetryOverviewCard: View {
    @ObservedObject var monitor: TelemetryMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                statCell(title: "实时下行 / 上行", value: "↓ \(formatSteerRate(monitor.downRateBps))  ↑ \(formatSteerRate(monitor.upRateBps))")
                Divider().frame(height: 28)
                statCell(title: "累计代理流量", value: formatSteerBytes(monitor.downloadTotal + monitor.uploadTotal))
                Divider().frame(height: 28)
                statCell(title: "活跃连接", value: "\(monitor.connections.count) 条")
                Spacer()
                Text(monitor.available ? "实时遥测已连接" : "等待本地服务遥测")
                    .font(.caption)
                    .foregroundStyle(monitor.available ? .green : .secondary)
            }
            ThroughputCanvasView(downKBps: monitor.downHistoryKBps, upKBps: monitor.upHistoryKBps)
        }
        .padding(.vertical, 6)
        .onAppear { monitor.start() }
    }

    private func statCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold).monospacedDigit())
        }
    }
}

struct LiveConnectionsView: View {
    @ObservedObject var monitor: TelemetryMonitor
    @ObservedObject var model: AppModel
    @State private var searchText: String = ""
    @State private var selectedID: String?

    private func formattedChains(_ conn: LiveConnectionItem) -> String {
        let mapped = conn.chains.map { model.displayName(forCompilerTag: $0) }.filter { !$0.isEmpty }
        return mapped.isEmpty ? "—" : mapped.joined(separator: " → ")
    }

    private func formattedRule(_ conn: LiveConnectionItem) -> String {
        model.formatRuleDisplay(rule: conn.rule, payload: conn.rulePayload)
    }

    private var filtered: [LiveConnectionItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return monitor.connections }
        return monitor.connections.filter {
            $0.targetDisplay.lowercased().contains(q)
                || $0.sourceIP.lowercased().contains(q)
                || formattedChains($0).lowercased().contains(q)
                || formattedRule($0).lowercased().contains(q)
        }
    }

    private var selectedConnection: LiveConnectionItem? {
        filtered.first(where: { $0.id == selectedID }) ?? filtered.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("过滤目标域名、来源 IP、规则或出口节点...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Button("刷新") { monitor.poll() }
                Button("断开全部", role: .destructive) { monitor.closeConnection(id: nil) }
                    .disabled(monitor.connections.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()

            HSplitView {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("目标与命中规则")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("协议")
                            .frame(width: 38, alignment: .center)
                        Text("出口链路")
                            .frame(width: 150, alignment: .trailing)
                        Text("下行流量")
                            .frame(width: 82, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    Divider()

                    List(filtered, selection: $selectedID) { conn in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(conn.targetDisplay)
                                    .font(.callout.weight(.medium).monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(conn.sourceIP) · \(formattedRule(conn))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(conn.network)
                                .font(.caption2.monospaced())
                                .frame(width: 38, alignment: .center)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            Text(formattedChains(conn))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(width: 150, alignment: .trailing)
                            Text("↓ \(formatSteerBytes(conn.download))")
                                .font(.caption.monospacedDigit())
                                .lineLimit(1)
                                .frame(width: 82, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                        .tag(conn.id)
                    }
                    .listStyle(.inset)
                }
                .frame(minWidth: 480)

                VStack(alignment: .leading, spacing: 10) {
                    if let c = selectedConnection {
                        Text("连接详情").font(.caption).foregroundStyle(.secondary)
                        Text(c.targetDisplay).font(.headline.monospaced()).textSelection(.enabled)
                        Divider()
                        detailRow("协议", c.network)
                        detailRow("来源 IP", c.sourceIP)
                        detailRow("命中规则", formattedRule(c))
                        detailRow("出口链路", formattedChains(c))
                        detailRow("下载 / 上传", "\(formatSteerBytes(c.download)) / \(formatSteerBytes(c.upload))")
                        Spacer()
                        let directReason = model.quickRuleUnavailableReason(for: c, direct: true)
                        let proxyReason = model.quickRuleUnavailableReason(for: c, direct: false)
                        HStack(spacing: 8) {
                            Button("设为直连规则") {
                                _ = model.createQuickRule(for: c, direct: true)
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(directReason != nil)
                            .help(directReason ?? "在默认规则前插入一条直连规则")

                            Button("设为代理规则") {
                                _ = model.createQuickRule(for: c, direct: false)
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(proxyReason != nil)
                            .help(proxyReason ?? "在默认规则前插入一条代理规则")
                        }
                        Button("断开此连接", role: .destructive) {
                            monitor.closeConnection(id: c.id)
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Text(monitor.available ? "暂无活跃连接" : "等待本地服务遥测")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(16)
                .frame(minWidth: 260, maxWidth: 340)
            }
        }
        .onAppear { monitor.start() }
    }

    private func detailRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(v)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
