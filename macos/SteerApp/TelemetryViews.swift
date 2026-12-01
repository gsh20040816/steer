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

    private var timer: Timer?
    private var prevDown: UInt64?
    private var prevUp: UInt64?
    private let clashBaseURL = URL(string: "http://127.0.0.1:9099")!

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.poll()
            }
        }
    }

    func poll() {
        let url = clashBaseURL.appendingPathComponent("connections")
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        Task {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    self.resetUnavailableState()
                    return
                }
                let decoded = try JSONDecoder().decode(ClashConnectionsPayload.self, from: data)
                self.apply(decoded)
            } catch {
                self.resetUnavailableState()
            }
        }
    }

    func resetUnavailableState() {
        available = false
        downRateBps = 0
        upRateBps = 0
        connections = []
        prevDown = nil
        prevUp = nil
    }

    func closeConnection(id: String?) {
        let target: URL
        if let id, !id.isEmpty {
            target = clashBaseURL.appendingPathComponent("connections").appendingPathComponent(id)
        } else {
            target = clashBaseURL.appendingPathComponent("connections")
        }
        var req = URLRequest(url: target)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 2.0
        Task {
            _ = try? await URLSession.shared.data(for: req)
            self.poll()
        }
    }

    private func apply(_ payload: ClashConnectionsPayload) {
        available = true
        if let pd = prevDown, let pu = prevUp,
           payload.downloadTotal >= pd, payload.uploadTotal >= pu {
            downRateBps = Double(payload.downloadTotal - pd) / 2.0
            upRateBps = Double(payload.uploadTotal - pu) / 2.0
        } else {
            downRateBps = 0
            upRateBps = 0
        }
        prevDown = payload.downloadTotal
        prevUp = payload.uploadTotal
        downloadTotal = payload.downloadTotal
        uploadTotal = payload.uploadTotal

        downHistoryKBps.removeFirst()
        downHistoryKBps.append(downRateBps / 1024.0)
        upHistoryKBps.removeFirst()
        upHistoryKBps.append(upRateBps / 1024.0)

        connections = (payload.connections ?? []).map { raw in
            LiveConnectionItem(
                id: raw.id,
                host: raw.metadata.host ?? "",
                destinationIP: raw.metadata.destinationIP ?? "",
                destinationPort: raw.metadata.destinationPort ?? "",
                sourceIP: raw.metadata.sourceIP ?? "",
                network: (raw.metadata.network ?? "").uppercased(),
                rule: raw.rule ?? "",
                rulePayload: raw.rulePayload ?? "",
                chains: raw.chains ?? [],
                download: raw.download,
                upload: raw.upload,
                start: raw.start ?? ""
            )
        }
    }
}

private struct ClashConnectionsPayload: Decodable {
    let downloadTotal: UInt64
    let uploadTotal: UInt64
    let connections: [RawConn]?

    struct RawConn: Decodable {
        let id: String
        let metadata: Meta
        let upload: UInt64
        let download: UInt64
        let start: String?
        let chains: [String]?
        let rule: String?
        let rulePayload: String?
    }
    struct Meta: Decodable {
        let network: String?
        let sourceIP: String?
        let destinationIP: String?
        let destinationPort: String?
        let host: String?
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
