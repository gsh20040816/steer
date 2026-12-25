// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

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
    let smartSwitches: [String: SmartSwitchRuntimeStatus]

    struct RawConnection: Decodable, Sendable {
        let id: String
        let host: String
        let destinationIP: String
        let destinationPort: String
        let sourceIP: String
        let sourcePort: String
        let inbound: String
        let listenerPort: UInt16?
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
            case sourcePort = "source_port"
            case inbound = "type"
            case listenerPort = "listener_port"
            case rulePayload = "rule_payload"
        }

        init(
            id: String,
            host: String = "",
            destinationIP: String = "",
            destinationPort: String = "",
            sourceIP: String = "",
            sourcePort: String = "",
            inbound: String = "",
            listenerPort: UInt16? = nil,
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
            self.sourcePort = sourcePort
            self.inbound = inbound
            self.listenerPort = listenerPort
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
            sourcePort = try container.decodeIfPresent(String.self, forKey: .sourcePort) ?? ""
            listenerPort = try container.decodeIfPresent(UInt16.self, forKey: .listenerPort)
            inbound = try container.decodeIfPresent(String.self, forKey: .inbound) ?? ""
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
        case smartSwitches = "smart_switches"
        case downloadTotal = "download_total"
        case uploadTotal = "upload_total"
    }

    init(
        available: Bool,
        downloadTotal: UInt64 = 0,
        uploadTotal: UInt64 = 0,
        connections: [RawConnection] = [],
        proxies: [String: TelemetryProxyInfo] = [:],
        smartSwitches: [String: SmartSwitchRuntimeStatus] = [:]
    ) {
        self.available = available
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.connections = connections
        self.proxies = proxies
        self.smartSwitches = smartSwitches
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? false
        downloadTotal = try container.decodeIfPresent(UInt64.self, forKey: .downloadTotal) ?? 0
        uploadTotal = try container.decodeIfPresent(UInt64.self, forKey: .uploadTotal) ?? 0
        connections = try container.decodeIfPresent([RawConnection].self, forKey: .connections) ?? []
        proxies = try container.decodeIfPresent([String: TelemetryProxyInfo].self, forKey: .proxies) ?? [:]
        smartSwitches = try container.decodeIfPresent([String: SmartSwitchRuntimeStatus].self, forKey: .smartSwitches) ?? [:]
    }
}

struct TunnelProbe: Sendable {
    let routeID: String
    let tunnelID: String
    let target: String
    let download: Bool

    var key: String { tunnelID + (download ? ":download" : ":connect") }
}

struct TelemetryBackendClient: Sendable {
    let fetchTelemetry: @Sendable () async throws -> TelemetrySnapshot
    let closeConnection: @Sendable (String?) async throws -> Void
    let selectProxy: @Sendable (String, String) async throws -> Void
    let testTunnel: @Sendable (TunnelProbe) async throws -> String
    let testDelay: @Sendable (String?, String?) async throws -> [String: Int]

    init(
        fetchTelemetry: @escaping @Sendable () async throws -> TelemetrySnapshot,
        closeConnection: @escaping @Sendable (String?) async throws -> Void,
        selectProxy: @escaping @Sendable (String, String) async throws -> Void,
        testTunnel: @escaping @Sendable (TunnelProbe) async throws -> String = { _ in throw BackendClientError.helperUnavailable },
        testDelay: @escaping @Sendable (String?, String?) async throws -> [String: Int] = { _, _ in [:] }
    ) {
        self.fetchTelemetry = fetchTelemetry
        self.closeConnection = closeConnection
        self.selectProxy = selectProxy
        self.testTunnel = testTunnel
        self.testDelay = testDelay
    }

    static let live = TelemetryBackendClient(
        fetchTelemetry: { try await NEBackendClient.fetchTelemetry() },
        closeConnection: { try await NEBackendClient.closeTelemetryConnection(id: $0) },
        selectProxy: { try await NEBackendClient.selectTelemetryProxy(group: $0, target: $1) },
        testTunnel: { try await NEBackendClient.testTunnel($0) },
        testDelay: { try await NEBackendClient.testTelemetryDelay(group: $0, target: $1) }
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
    @Published var smartSwitches: [String: SmartSwitchRuntimeStatus] = [:]
    private var delayRequests = Set<String>()
    var isTestingDelay: Bool { !delayRequests.isEmpty }
    @Published private(set) var runningDelayTags = Set<String>()
    @Published private(set) var testingTunnels = Set<String>()
    @Published private(set) var runningTunnels = Set<String>()
    @Published private(set) var tunnelResults: [String: ProbeLatestPresentation] = [:]
    @Published private(set) var testingDelayTags: Set<String> = []
    @Published private(set) var failedDelayTags: Set<String> = []
    private var delaySequence: UInt64 = 0
    @Published var memberDelays: [String: Int] = [:]
    @Published private var requestedSelections: [String: String] = [:]
    @Published private(set) var selectionErrors: [String: String] = [:]
    var pendingSelections: Set<String> { Set(requestedSelections.keys) }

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
                guard let self, !self.isTimerPollInFlight, self.requestedSelections.isEmpty else { return }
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
                self.confirmSelections()
            } catch {
                guard sequence == self.pollSequence, self.activeSelectCount == 0 else { return }
                self.resetUnavailableState()
                self.confirmSelections()
            }
        }
    }

    func resetUnavailableState() {
        if available { available = false }
        if downRateBps != 0 { downRateBps = 0 }
        if upRateBps != 0 { upRateBps = 0 }
        if !connections.isEmpty { connections = [] }
        if !proxies.isEmpty { proxies = [:] }
        if !smartSwitches.isEmpty { smartSwitches = [:] }
        invalidateDelays()
        prevDown = nil
        prevUp = nil
        prevPollTime = nil
    }

    func invalidateDelays() {
        delaySequence &+= 1
        if !memberDelays.isEmpty { memberDelays = [:] }
        if !failedDelayTags.isEmpty { failedDelayTags = [] }
        if !testingDelayTags.isEmpty { testingDelayTags = [] }
        delayRequests.removeAll()
        if !runningDelayTags.isEmpty { runningDelayTags = [] }
        if !testingTunnels.isEmpty { testingTunnels = [] }
        if !runningTunnels.isEmpty { runningTunnels = [] }
        if !tunnelResults.isEmpty { tunnelResults = [:] }
    }

    func delayMS(for tag: String) -> Int? {
        guard !failedDelayTags.contains(tag), !testingDelayTags.contains(tag) else { return nil }
        if let live = memberDelays[tag], live > 0 { return live }
        if let hist = proxies[tag]?.delayMS, hist > 0 { return hist }
        return nil
    }

    func testRouteDelays(groups: [String], targets: [String]) {
        for group in groups where !group.isEmpty {
            enqueueDelay(group: group, target: nil, tags: proxies[group]?.all ?? [])
        }
        for tag in targets where !tag.isEmpty && !testingDelayTags.contains(tag) {
            enqueueDelay(group: nil, target: tag, tags: [tag])
        }
    }

    private func enqueueDelay(group: String?, target: String?, tags: [String]) {
        let key = group.map { "group:" + $0 } ?? "target:" + (target ?? "")
        guard delayRequests.insert(key).inserted else { return }
        let sequence = delaySequence
        testingDelayTags.formUnion(tags)
        ProbeQueue.connections.enqueue { [weak self] in
            guard let self, self.delaySequence == sequence else { return }
            self.runningDelayTags.formUnion(tags)
            let batch = (try? await self.client.testDelay(group, target)) ?? [:]
            guard self.delaySequence == sequence else { return }
            for tag in tags.isEmpty ? Array(batch.keys) : tags {
                if let ms = batch[tag], ms > 0 {
                    self.memberDelays[tag] = ms
                    self.failedDelayTags.remove(tag)
                } else {
                    self.memberDelays[tag] = nil
                    self.failedDelayTags.insert(tag)
                }
            }
            self.delayRequests.remove(key)
            self.runningDelayTags.subtract(tags)
            self.testingDelayTags.subtract(tags)
            if !self.isTestingDelay { self.poll() }
        }
    }

    func testTunnel(_ probe: TunnelProbe) {
        guard available, !probe.target.isEmpty, !testingTunnels.contains(probe.key) else { return }
        let sequence = delaySequence
        testingTunnels.insert(probe.key)
        ProbeQueue.forTest(download: probe.download).enqueue { [weak self] in
            guard let self, self.delaySequence == sequence else { return }
            self.runningTunnels.insert(probe.key)
            let result: ProbeLatestPresentation
            do {
                let value = try await self.client.testTunnel(probe)
                result = .init(id: probe.target, text: value, compact: value, ok: true, stale: false)
            } catch {
                result = .init(id: probe.target, text: error.localizedDescription, compact: "失败", ok: false, stale: false)
            }
            guard self.delaySequence == sequence else { return }
            self.tunnelResults[probe.key] = result
            self.runningTunnels.remove(probe.key)
            self.testingTunnels.remove(probe.key)
        }
    }

    func triggerSmartSwitch(routeID: String?, groupTag: String? = nil) {
        let groupKey: String? = groupTag ?? routeID.map { key in
            let base = key.split(separator: "#", maxSplits: 1).first.map(String.init) ?? key
            if base.hasSuffix(":udp") {
                return "steer-route-\(base.dropLast(4))-udp"
            }
            return "steer-route-\(base)"
        }
        if let groupKey { selectionErrors[groupKey] = nil }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await NEBackendClient.triggerSelectorAuto(routeID: routeID)
                try? await Task.sleep(nanoseconds: 250_000_000)
                self.poll()
            } catch {
                if let groupKey {
                    self.selectionErrors[groupKey] = error.localizedDescription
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

    /// Only expose an active outlet when the running selector matches the draft.
    func activeTarget(for selector: RouteSelector, connected: Bool) -> String? {
        guard connected, available, let proxy = proxies[selector.group],
              proxy.type.caseInsensitiveCompare("selector") == .orderedSame,
              selector.memberProblem == nil else { return nil }
        let tags = selector.members.map(\.tag)
        guard proxy.all == tags, tags.contains(proxy.now) else { return nil }
        return proxy.now
    }

    func selectRoute(_ selector: RouteSelector, target: String, connected: Bool) {
        guard let current = activeTarget(for: selector, connected: connected),
              current != target, selector.members.contains(where: { $0.tag == target }) else { return }
        selectProxy(group: selector.group, target: target)
    }

    func selectProxy(group: String, target: String) {
        let cleanGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGroup.isEmpty, !cleanTarget.isEmpty, requestedSelections[cleanGroup] == nil,
              available, let current = proxies[cleanGroup], current.now != cleanTarget,
              current.type.caseInsensitiveCompare("selector") == .orderedSame,
              current.all.contains(cleanTarget) else { return }

        // Keep showing the last live choice until a fresh snapshot confirms the change.
        pollSequence &+= 1
        requestedSelections[cleanGroup] = cleanTarget
        selectionErrors[cleanGroup] = nil
        activeSelectCount += 1
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.client.selectProxy(cleanGroup, cleanTarget)
            } catch {
                self.selectionErrors[cleanGroup] = "切换失败，请重试"
                self.requestedSelections[cleanGroup] = nil
            }
            self.activeSelectCount -= 1
            if self.activeSelectCount == 0, !self.requestedSelections.isEmpty {
                self.poll()
            }
        }
    }

    private func confirmSelections() {
        guard !requestedSelections.isEmpty else { return }
        for (group, target) in requestedSelections where proxies[group]?.now != target {
            selectionErrors[group] = available ? "运行中的出口与所选不一致，请重试" : "暂时无法确认切换结果"
        }
        requestedSelections.removeAll()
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
        if smartSwitches != payload.smartSwitches { smartSwitches = payload.smartSwitches }
        for (tag, info) in payload.proxies where info.delayMS > 0 {
            if memberDelays[tag] == nil && !failedDelayTags.contains(tag) && !testingDelayTags.contains(tag) {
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
                start: raw.start,
                sourcePort: raw.sourcePort,
                inbound: raw.inbound,
                listenerPort: raw.listenerPort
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
                Spacer()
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
    var isActive = true
    @State private var searchText: String = ""
    @State private var selectedID: String?
    var lookupOwners: @Sendable ([ConnectionOwners.Query]) -> [ConnectionOwners.Query: ConnectionOwner] = { ConnectionOwners.lookup($0) }
    @State private var owners: [ConnectionOwners.Query: ConnectionOwner] = [:]
    @State private var sourceFilter: String?
    @State private var inspectorWidth: CGFloat = 300
    @State private var dragStartInspectorWidth: CGFloat?
    var regions = IPRegionDisplay()

    private var searchedIP: String? {
        guard regions.enabled else { return nil }
        return IPRegion.literal(searchText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var regionAddresses: Set<String> {
        guard regions.enabled else { return [] }
        var addresses = Set(monitor.connections.map(\.regionIP))
        addresses.formUnion(monitor.connections.map(\.sourceIP))
        if let searchedIP { addresses.insert(searchedIP) }
        addresses.remove("")
        return addresses
    }

    private func owner(_ item: LiveConnectionItem) -> ConnectionOwner? {
        ConnectionOwners.Query(item).flatMap { owners[$0] }
    }

    private var filtering: Bool {
        sourceFilter != nil || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor private func resolve(_ queries: [ConnectionOwners.Query]) async {
        let active = Set(queries)
        let retained = owners.filter { active.contains($0.key) }
        let missing = active.filter { retained[$0] == nil }
        if owners != retained { owners = retained }
        guard !missing.isEmpty else { return }
        let lookup = lookupOwners
        let job = Task.detached(priority: .utility) { lookup(Array(missing)) }
        let found = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        guard !Task.isCancelled, !found.isEmpty else { return }
        owners.merge(found) { _, latest in latest }
    }

    private func formattedChains(_ conn: LiveConnectionItem) -> String {
        let mapped = conn.forwardChain.map { model.displayName(forCompilerTag: $0) }.filter { !$0.isEmpty }
        return mapped.isEmpty ? "—" : mapped.joined(separator: " → ")
    }

    private func formattedRule(_ conn: LiveConnectionItem) -> String {
        model.formatRuleDisplay(rule: conn.rule, payload: conn.rulePayload)
    }

    private var filtered: [LiveConnectionItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard filtering else { return monitor.connections }
        return monitor.connections.filter { item in
            let source = owner(item)
            guard sourceFilter == nil || source?.label == sourceFilter else { return false }
            return item.matches(q, owner: source)
                || regions[item.regionIP]?.matches(q) == true
                || regions[item.sourceIP]?.matches(q) == true
                || formattedChains(item).lowercased().contains(q)
                || formattedRule(item).lowercased().contains(q)
        }
    }

    var body: some View {
        // Keep filter and selection state across tabs without looking up
        // process owners or rebuilding a hidden split view.
        if isActive { connectionList }
    }

    private var connectionList: some View {
        let queries = monitor.connections.compactMap(ConnectionOwners.Query.init)
        let addresses = regionAddresses
        let rows = filtered
        let selectedConnection = rows.first(where: { $0.id == selectedID }) ?? rows.first
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let sourceFilter {
                    Button { self.sourceFilter = nil } label: {
                        Label(sourceFilter, systemImage: "xmark.circle.fill").lineLimit(1)
                    }.help("取消来源筛选").frame(maxWidth: 165)
                }
                TextField(regions.enabled ? "搜索应用、进程、PID、IP、地区、规则或出口" : "搜索应用、进程、PID、地址、规则或出口", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .help(regions.enabled ? "可按地区或「广播 IP」筛选。输入完整 IP 可离线查看使用地和注册地。" : "开启「IP 旗帜」后可离线查看地区。")
                regions.toggle
                if filtering {
                    Text("\(rows.count) / \(monitor.connections.count)").foregroundStyle(.secondary).monospacedDigit()
                    Button("清除") { searchText = ""; sourceFilter = nil }
                }
                Button("刷新") { monitor.poll() }
                Button("断开全部", role: .destructive) { monitor.closeConnection(id: nil) }
                    .disabled(monitor.connections.isEmpty || filtering)
                    .help(filtering ? "清除筛选后才能断开全部连接" : "断开所有活跃连接")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            regions.warning
            if let ip = searchedIP, let info = regions[ip] {
                HStack(spacing: 12) {
                    Text(ip).monospaced().textSelection(.enabled)
                    Text(info.summary)
                    Spacer()
                }
                .font(.callout).padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()

            GeometryReader { geo in
                let maxInspector = max(240, min(380, floor(geo.size.width - 420)))
                let effectiveInspector = min(max(inspectorWidth, 240), min(maxInspector, floor(geo.size.width * 0.42)))
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text("目标 / 来源与规则")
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

                        List(rows, selection: $selectedID) { conn in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        regions.badge(conn.regionIP)
                                        Text(conn.targetDisplay)
                                            .font(.callout.weight(.medium).monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(conn.targetDisplay)
                                    }
                                    HStack(spacing: 5) {
                                        let source = owner(conn)
                                        Text(source?.label ?? conn.sourceDisplay)
                                            .fontWeight(.medium)
                                            .layoutPriority(1)
                                            .help(source?.detail ?? conn.sourceDisplay)
                                        Text("· \(formattedRule(conn))").foregroundStyle(.secondary)
                                    }.font(.caption).lineLimit(1)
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
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                    inspectorResizeHandle(currentWidth: effectiveInspector, maxWidth: maxInspector)

                    VStack(alignment: .leading, spacing: 10) {
                        if let c = selectedConnection {
                            let source = owner(c)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("连接详情").font(.caption).foregroundStyle(.secondary)
                                    Text(c.targetDisplay).font(.headline.monospaced()).textSelection(.enabled)
                                    if !c.regionIP.isEmpty, c.host != c.regionIP, !c.host.isEmpty {
                                        detailRow("目标 IP", c.regionIP)
                                    }
                                    if let info = regions[c.regionIP] {
                                        detailRow("使用地（估算）", info.location.title)
                                        detailRow("注册地", info.registration?.title ?? "未知")
                                        if info.isBroadcast {
                                            Label("广播 IP · 注册地与估算使用地不同", systemImage: "globe")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Divider()
                                    if c.isRemotePeer {
                                        detailRow("来源", "WireGuard 设备")
                                    } else {
                                        detailRow("来源应用", source?.application ?? (source == nil ? "未识别" : "独立进程"))
                                        detailRow("进程", source?.detail ?? "未识别")
                                        if let source, sourceFilter == nil {
                                            Button(source.application == nil ? "只看此进程名" : "只看此应用") {
                                                sourceFilter = source.label
                                            }.buttonStyle(.link).font(.caption)
                                        }
                                    }
                                    detailRow("来源地址", c.sourceDisplay)
                                    if let info = regions[c.sourceIP] {
                                        detailRow("来源地区", info.summary)
                                    }
                                    Divider()
                                    detailRow("协议", c.network)
                                    detailRow("命中规则", formattedRule(c))
                                    detailRow("出口链路", formattedChains(c))
                                    if let input = DomainInput(connection: c) {
                                        Button(input.isIP ? "诊断此 IP" : "诊断此域名") { model.openDomainDiagnosis(input) }
                                            .buttonStyle(.link).font(.caption)
                                            .help("带入目标、协议和目标端口，不自动发起查询")
                                    }
                                    if model.isRunning, !model.isDirty, !model.overviewLifecycle.pendingApply,
                                       let focus = RoutingGraph(model: model).connectionFocus(
                                           rule: c.rule, payload: c.rulePayload, chains: c.chains
                                       ) {
                                        Button("在分流图中查看") {
                                            model.navigation.flowFocus = focus
                                            model.navigateToDestination("flow")
                                        }
                                        .buttonStyle(.link).font(.caption)
                                        .help("查看当前出口与关联规则。已有连接可能仍在使用先前的出口。")
                                    }
                                    detailRow("下载 / 上传", "\(formatSteerBytes(c.download)) / \(formatSteerBytes(c.upload))")
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                            Text(monitor.available ? (filtering ? "没有符合筛选条件的连接" : "暂无活跃连接") :
                                 (model.isRunning ? "等待本地服务遥测" : "Steer 未连接，连接后可查看实时流量。"))
                                .multilineTextAlignment(.center)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(16)
                    .frame(width: effectiveInspector)
                    .frame(maxHeight: .infinity)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { monitor.start() }
        .task(id: queries) { await resolve(queries) }
        .task(id: regions.revisionKey(addresses)) { await regions.load(addresses) }
        .onDisappear { owners = [:] }
    }

    @ViewBuilder
    private func inspectorResizeHandle(currentWidth: CGFloat, maxWidth: CGFloat) -> some View {
        let handle = Rectangle()
            .fill(Color.clear)
            .frame(width: 7)
            .overlay { Divider() }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        let base = dragStartInspectorWidth ?? currentWidth
                        if dragStartInspectorWidth == nil { dragStartInspectorWidth = base }
                        inspectorWidth = min(max(base - value.translation.width, 240), maxWidth)
                    }
                    .onEnded { _ in dragStartInspectorWidth = nil }
            )
            .help("拖动调整详情栏宽度")
        if #available(macOS 15.0, *) {
            handle.pointerStyle(.columnResize)
        } else {
            handle
        }
    }

    private func detailRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).font(.caption).foregroundStyle(.secondary).fixedSize()
            Spacer()
            Text(v)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
