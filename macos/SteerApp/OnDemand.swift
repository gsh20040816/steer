// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import NetworkExtension
import SwiftUI
#if canImport(SteerShared)
import SteerShared
#endif

struct OnDemandSettings: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var keepActiveOnQuit: Bool = true
    var disconnectOnSleep: Bool = false
    var rules: [OnDemandRuleDraft] = []

    var activeRules: [OnDemandRuleDraft] {
        rules.filter(\.enabled)
    }

    func validate() -> [String] {
        guard enabled else { return [] }
        var issues: [String] = []
        if activeRules.isEmpty {
            issues.append("启用自动启停至少需要一条已启用的规则。")
        }
        for (idx, rule) in rules.enumerated() where rule.enabled {
            let label = rule.displayName(index: idx)
            issues.append(contentsOf: rule.validate(label: label))
        }
        return issues
    }

    func buildNERules() throws -> [NEOnDemandRule] {
        let issues = validate()
        if let first = issues.first {
            throw BackendClientError.processFailed(first)
        }
        return try activeRules.map { try $0.toNERule() }
    }
}

struct OnDemandRuleDraft: Codable, Equatable, Identifiable, Sendable {
    enum Action: String, Codable, CaseIterable, Identifiable, Sendable {
        case connect
        case disconnect
        case ignore
        case evaluateConnection = "evaluate_connection"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .connect: return "自动启动"
            case .disconnect: return "自动断开"
            case .ignore: return "保持不变"
            case .evaluateConnection: return "按域名评估"
            }
        }

        var detail: String {
            switch self {
            case .connect: return "系统存在网络访问时自动启动 Steer"
            case .disconnect: return "若 Steer 正在运行则自动断开，且不自动启动"
            case .ignore: return "不启动也不断开，保持当前手动状态"
            case .evaluateConnection: return "仅当访问匹配的域名且需要时才启动 Steer"
            }
        }

        var symbol: String {
            switch self {
            case .connect: return "bolt.fill"
            case .disconnect: return "power"
            case .ignore: return "pause.circle"
            case .evaluateConnection: return "globe"
            }
        }

        var color: Color {
            switch self {
            case .connect: return .green
            case .disconnect: return .orange
            case .ignore: return .secondary
            case .evaluateConnection: return .accentColor
            }
        }
    }

    enum InterfaceType: String, Codable, CaseIterable, Identifiable, Sendable {
        case any
        case wiFi = "wifi"
        case ethernet

        var id: String { rawValue }

        var title: String {
            switch self {
            case .any: return "任意网络"
            case .wiFi: return "仅 Wi-Fi"
            case .ethernet: return "仅有线以太网"
            }
        }

        var neValue: NEOnDemandRuleInterfaceType {
            switch self {
            case .any: return .any
            case .wiFi: return .wiFi
            case .ethernet: return .ethernet
            }
        }
    }

    var id: UUID = UUID()
    var enabled: Bool = true
    var name: String = ""
    var action: Action = .disconnect
    var interfaceType: InterfaceType = .any
    var ssids: [String] = []
    var dnsServers: [String] = []
    var dnsSearchDomains: [String] = []
    var probeURL: String = ""
    var connectionRules: [EvaluateConnectionRuleDraft] = []

    func displayName(index: Int) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "规则 \(index + 1)" : trimmed
    }

    var conditionSummary: String {
        var parts: [String] = []
        if interfaceType != .any {
            parts.append(interfaceType.title)
        }
        let cleanSSIDs = Self.cleanedSSIDs(ssids)
        if !cleanSSIDs.isEmpty {
            let preview = cleanSSIDs.prefix(3).joined(separator: "、")
            let suffix = cleanSSIDs.count > 3 ? " 等 \(cleanSSIDs.count) 个" : ""
            parts.append("SSID: \(preview)\(suffix)")
        }
        let cleanDNS = Self.cleanedTokens(dnsServers)
        if !cleanDNS.isEmpty {
            parts.append("DNS: \(cleanDNS.joined(separator: "、"))")
        }
        let cleanDomains = Self.cleanedTokens(dnsSearchDomains)
        if !cleanDomains.isEmpty {
            parts.append("搜索域: \(cleanDomains.joined(separator: "、"))")
        }
        let cleanURL = probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanURL.isEmpty {
            parts.append("探测: \(cleanURL)")
        }
        if action == .evaluateConnection {
            parts.append("域名评估 \(connectionRules.count) 条")
        }
        return parts.isEmpty ? "任意网络（兜底）" : parts.joined(separator: " · ")
    }

    func validate(label: String) -> [String] {
        var issues: [String] = []
        let cleanSSIDs = Self.cleanedSSIDs(ssids)
        if !cleanSSIDs.isEmpty && interfaceType != .wiFi {
            issues.append("「\(label)」指定了 Wi-Fi SSID，网络接口类型必须为「仅 Wi-Fi」。")
        }
        for ssid in cleanSSIDs where ssid.utf8.count > 32 {
            issues.append("「\(label)」的 SSID「\(ssid)」超过 IEEE 802.11 规范的 32 字节上限。")
        }
        for dns in Self.cleanedTokens(dnsServers) {
            if DomainInput.canonicalIP(dns) == nil {
                issues.append("「\(label)」的 DNS 服务器地址「\(dns)」不是合法的 IPv4 或 IPv6 地址。")
            }
        }
        for domain in Self.cleanedTokens(dnsSearchDomains) {
            if !Self.isValidDomainMatch(domain) {
                issues.append("「\(label)」的 DNS 搜索域「\(domain)」格式不合法（请填写纯域名，不含协议、路径或通配符）。")
            }
        }
        let cleanProbe = probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanProbe.isEmpty && Self.validHTTPURL(cleanProbe) == nil {
            issues.append("「\(label)」的探测 URL「\(cleanProbe)」必须是合法的 http:// 或 https:// 地址，且不能包含用户名、密码或锚点。")
        }
        if action == .evaluateConnection {
            if connectionRules.isEmpty {
                issues.append("「\(label)」选择了「按域名评估」，至少需要添加一条域名评估规则。")
            }
            for (idx, sub) in connectionRules.enumerated() {
                issues.append(contentsOf: sub.validate(parentLabel: label, index: idx))
            }
        }
        return issues
    }

    func toNERule() throws -> NEOnDemandRule {
        let rule: NEOnDemandRule
        switch action {
        case .connect:
            rule = NEOnDemandRuleConnect()
        case .disconnect:
            rule = NEOnDemandRuleDisconnect()
        case .ignore:
            rule = NEOnDemandRuleIgnore()
        case .evaluateConnection:
            let eval = NEOnDemandRuleEvaluateConnection()
            eval.connectionRules = try connectionRules.map { try $0.toNEEvaluateConnectionRule() }
            rule = eval
        }
        let cleanSSIDs = Self.cleanedSSIDs(ssids)
        rule.interfaceTypeMatch = cleanSSIDs.isEmpty ? interfaceType.neValue : .wiFi
        rule.ssidMatch = cleanSSIDs.isEmpty ? nil : cleanSSIDs
        let cleanDNS = Self.cleanedTokens(dnsServers).compactMap { DomainInput.canonicalIP($0) }
        rule.dnsServerAddressMatch = cleanDNS.isEmpty ? nil : cleanDNS
        let cleanSearch = Self.cleanedTokens(dnsSearchDomains)
        rule.dnsSearchDomainMatch = cleanSearch.isEmpty ? nil : cleanSearch
        let cleanProbe = probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.probeURL = cleanProbe.isEmpty ? nil : Self.validHTTPURL(cleanProbe)
        return rule
    }

    /// Split strictly on newlines so IEEE 802.11 SSIDs containing commas or semicolons remain intact.
    static func parseSSIDs(_ raw: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .newlines)
            guard !trimmed.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    static func cleanedSSIDs(_ list: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in list {
            let item = raw.trimmingCharacters(in: .newlines)
            guard !item.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    static func parseTokens(_ raw: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let separators = CharacterSet(charactersIn: ",，、;； \t\r\n")
        for token in raw.components(separatedBy: separators) {
            let item = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty, seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    static func cleanedTokens(_ list: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in list {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty, seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    static func isValidDomainMatch(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 253,
              !trimmed.contains("://"), !trimmed.contains("/"), !trimmed.contains("*"),
              !trimmed.contains(where: \.isWhitespace) else { return false }
        let normalized = trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : trimmed
        let stripped = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        let labels = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        return labels.allSatisfy { part in
            !part.isEmpty && part.utf8.count <= 63 && part.first != "-" && part.last != "-"
                && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }

    static func validHTTPURL(_ raw: String) -> URL? {
        guard !raw.contains(where: \.isWhitespace),
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else { return nil }
        return components.url
    }
}

struct EvaluateConnectionRuleDraft: Codable, Equatable, Identifiable, Sendable {
    enum Action: String, Codable, CaseIterable, Identifiable, Sendable {
        case connectIfNeeded = "connect_if_needed"
        case neverConnect = "never_connect"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .connectIfNeeded: return "无法直连时启动"
            case .neverConnect: return "不触发启动"
            }
        }

        var neValue: NEEvaluateConnectionRuleAction {
            switch self {
            case .connectIfNeeded: return .connectIfNeeded
            case .neverConnect: return .neverConnect
            }
        }
    }

    var id: UUID = UUID()
    var action: Action = .connectIfNeeded
    var matchDomains: [String] = []
    var useDNSServers: [String] = []
    var probeURL: String = ""

    func validate(parentLabel: String, index: Int) -> [String] {
        var issues: [String] = []
        let domains = OnDemandRuleDraft.cleanedTokens(matchDomains)
        if domains.isEmpty {
            issues.append("「\(parentLabel)」的第 \(index + 1) 条域名评估规则未填写匹配域名。")
        }
        for domain in domains where !OnDemandRuleDraft.isValidDomainMatch(domain) {
            issues.append("「\(parentLabel)」的第 \(index + 1) 条域名评估规则中域名「\(domain)」格式不合法。")
        }
        if action == .connectIfNeeded {
            for dns in OnDemandRuleDraft.cleanedTokens(useDNSServers) {
                if DomainInput.canonicalIP(dns) == nil {
                    issues.append("「\(parentLabel)」的第 \(index + 1) 条域名评估规则中 DNS「\(dns)」不是合法 IP。")
                }
            }
            let cleanProbe = probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanProbe.isEmpty && OnDemandRuleDraft.validHTTPURL(cleanProbe) == nil {
                issues.append("「\(parentLabel)」的第 \(index + 1) 条域名评估规则中探测 URL 不合法。")
            }
        }
        return issues
    }

    func toNEEvaluateConnectionRule() throws -> NEEvaluateConnectionRule {
        let domains = OnDemandRuleDraft.cleanedTokens(matchDomains)
        guard !domains.isEmpty else {
            throw BackendClientError.processFailed("域名评估规则至少需要一个域名。")
        }
        let rule = NEEvaluateConnectionRule(matchDomains: domains, andAction: action.neValue)
        if action == .connectIfNeeded {
            let dns = OnDemandRuleDraft.cleanedTokens(useDNSServers).compactMap { DomainInput.canonicalIP($0) }
            rule.useDNSServers = dns.isEmpty ? nil : dns
            let cleanProbe = probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
            rule.probeURL = cleanProbe.isEmpty ? nil : OnDemandRuleDraft.validHTTPURL(cleanProbe)
        }
        return rule
    }
}

enum OnDemandPreset: String, CaseIterable, Identifiable {
    case trustedWiFiDisconnect
    case onlyListedWiFiConnect
    case wifiOnlyKeepEthernet
    case intranetDNSAuto
    case domainEvaluate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .trustedWiFiDisconnect: return "信任 Wi-Fi 自动停止（离开自动启动）"
        case .onlyListedWiFiConnect: return "仅指定 Wi-Fi 自动启动（其余自动停止）"
        case .wifiOnlyKeepEthernet: return "仅 Wi-Fi 自动启停（有线网保持不变）"
        case .intranetDNSAuto: return "按内网 DNS 特征自动停止（Wi-Fi 与有线通用）"
        case .domainEvaluate: return "仅访问特定内网域名时按需启动"
        }
    }

    func makeRules() -> [OnDemandRuleDraft] {
        switch self {
        case .trustedWiFiDisconnect:
            return [
                OnDemandRuleDraft(
                    name: "信任 Wi-Fi 自动停止",
                    action: .disconnect,
                    interfaceType: .wiFi,
                    ssids: ["Home-WiFi"]
                ),
                OnDemandRuleDraft(
                    name: "其他网络自动启动",
                    action: .connect,
                    interfaceType: .any
                ),
            ]
        case .onlyListedWiFiConnect:
            return [
                OnDemandRuleDraft(
                    name: "指定 Wi-Fi 自动启动",
                    action: .connect,
                    interfaceType: .wiFi,
                    ssids: ["Public-WiFi"]
                ),
                OnDemandRuleDraft(
                    name: "其他网络自动停止",
                    action: .disconnect,
                    interfaceType: .any
                ),
            ]
        case .wifiOnlyKeepEthernet:
            return [
                OnDemandRuleDraft(
                    name: "有线以太网保持现状",
                    action: .ignore,
                    interfaceType: .ethernet
                ),
                OnDemandRuleDraft(
                    name: "信任 Wi-Fi 自动停止",
                    action: .disconnect,
                    interfaceType: .wiFi,
                    ssids: ["Home-WiFi"]
                ),
                OnDemandRuleDraft(
                    name: "其他 Wi-Fi 自动启动",
                    action: .connect,
                    interfaceType: .wiFi
                ),
            ]
        case .intranetDNSAuto:
            return [
                OnDemandRuleDraft(
                    name: "内网 DNS 自动停止",
                    action: .disconnect,
                    interfaceType: .any,
                    dnsServers: ["192.168.1.1"]
                ),
                OnDemandRuleDraft(
                    name: "其他网络自动启动",
                    action: .connect,
                    interfaceType: .any
                ),
            ]
        case .domainEvaluate:
            return [
                OnDemandRuleDraft(
                    name: "访问指定域名时按需启动",
                    action: .evaluateConnection,
                    interfaceType: .any,
                    connectionRules: [
                        EvaluateConnectionRuleDraft(
                            action: .connectIfNeeded,
                            matchDomains: ["intranet.example"]
                        )
                    ]
                ),
            ]
        }
    }
}

struct OnDemandSystemStatus: Equatable, Sendable {
    var hasProfile: Bool = false
    var isOnDemandEnabled: Bool = false
    var ruleCount: Int = 0
    var disconnectOnSleep: Bool = false
}

@MainActor
final class OnDemandStore: ObservableObject {
    static let shared = OnDemandStore(paths: .shared)

    private static let pausedManualKey = "steer.ondemand.pausedByManualDisconnect"
    private static let pausedQuitKey = "steer.ondemand.pausedByAppQuit"
    private let fileURL: URL

    @Published private(set) var settings: OnDemandSettings
    @Published private(set) var systemStatus = OnDemandSystemStatus()
    @Published private(set) var pausedByManualDisconnect: Bool
    @Published private(set) var pausedByAppQuit: Bool
    @Published private(set) var isApplying = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    init(paths: NEStoragePaths = .shared) {
        self.fileURL = URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("on-demand-v1.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(OnDemandSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = OnDemandSettings()
        }
        self.pausedByManualDisconnect = UserDefaults.standard.bool(forKey: Self.pausedManualKey)
        self.pausedByAppQuit = UserDefaults.standard.bool(forKey: Self.pausedQuitKey)
    }

    var shouldKeepActiveOnQuit: Bool {
        settings.enabled
            && settings.keepActiveOnQuit
            && !pausedByManualDisconnect
            && systemStatus.isOnDemandEnabled
    }

    func markPausedByManualDisconnect() {
        guard settings.enabled else { return }
        pausedByManualDisconnect = true
        pausedByAppQuit = false
        UserDefaults.standard.set(true, forKey: Self.pausedManualKey)
        UserDefaults.standard.set(false, forKey: Self.pausedQuitKey)
        systemStatus.isOnDemandEnabled = false
    }

    func markPausedByAppQuit() {
        guard settings.enabled else { return }
        pausedByAppQuit = true
        UserDefaults.standard.set(true, forKey: Self.pausedQuitKey)
        systemStatus.isOnDemandEnabled = false
    }

    func clearPausedFlags() {
        if pausedByManualDisconnect {
            pausedByManualDisconnect = false
            UserDefaults.standard.set(false, forKey: Self.pausedManualKey)
        }
        if pausedByAppQuit {
            pausedByAppQuit = false
            UserDefaults.standard.set(false, forKey: Self.pausedQuitKey)
        }
    }

    func clearPausedByManualDisconnect() {
        clearPausedFlags()
    }

    func saveLocal(_ next: OnDemandSettings) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(next)
        try Self.writePrivateAtomic(data, to: fileURL)
        settings = next
    }

    private static func writePrivateAtomic(_ data: Data, to target: URL) throws {
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".ondemand-\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var committed = false
        defer {
            close(fd)
            if !committed { _ = Darwin.unlink(tmp.path) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        guard fsync(fd) == 0, Darwin.rename(tmp.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        committed = true
    }

    func resetForUninstall(removeUserData: Bool) {
        clearPausedFlags()
        systemStatus = OnDemandSystemStatus()
        statusMessage = nil
        errorMessage = nil
        if removeUserData {
            try? FileManager.default.removeItem(at: fileURL)
            settings = OnDemandSettings()
        }
    }

    func updateSystemStatusForTesting(_ status: OnDemandSystemStatus) {
        systemStatus = status
    }

    func refreshSystemStatus(client: NEBackendClient = NEBackendClient()) async {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let live = await client.readOnDemandSystemStatus()
        systemStatus = live
        if live.isOnDemandEnabled && (pausedByManualDisconnect || pausedByAppQuit) {
            clearPausedFlags()
        }
    }

    func restoreAfterAppQuitIfNeeded(client: NEBackendClient = NEBackendClient()) async {
        guard Bundle.main.bundleURL.pathExtension == "app",
              settings.enabled,
              pausedByAppQuit,
              !pausedByManualDisconnect else { return }
        _ = await apply(settings, client: client)
    }

    func apply(_ draft: OnDemandSettings, client: NEBackendClient = NEBackendClient()) async -> Bool {
        guard !isApplying else { return false }
        let issues = draft.validate()
        if let first = issues.first {
            errorMessage = first
            statusMessage = nil
            return false
        }
        isApplying = true
        errorMessage = nil
        statusMessage = nil
        defer { isApplying = false }
        do {
            // Apply to system VPN preferences FIRST so local state never diverges on failure.
            try await client.applyOnDemand(draft)
            try saveLocal(draft)
            clearPausedFlags()
            await refreshSystemStatus(client: client)
            statusMessage = draft.enabled
                ? "已将 \(draft.activeRules.count) 条自动启停规则写入系统 VPN 配置。"
                : "已关闭系统自动启停。"
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func resumeAfterManualDisconnect(client: NEBackendClient = NEBackendClient()) async {
        guard settings.enabled else { return }
        _ = await apply(settings, client: client)
    }

    func syncSnapshotNow(client: NEBackendClient = NEBackendClient()) async {
        guard Bundle.main.bundleURL.pathExtension == "app", settings.enabled else { return }
        let current = settings
        try? await client.refreshOnDemandSnapshotIfActive(settings: current)
    }
}

struct OnDemandSettingsView: View {
    private enum RuleEditorTarget: Identifiable {
        case add(OnDemandRuleDraft)
        case edit(OnDemandRuleDraft)

        var id: UUID {
            switch self {
            case let .add(rule), let .edit(rule): return rule.id
            }
        }

        var rule: OnDemandRuleDraft {
            switch self {
            case let .add(rule), let .edit(rule): return rule
            }
        }

        var isNew: Bool {
            if case .add = self { return true }
            return false
        }
    }

    @ObservedObject var model: AppModel
    @ObservedObject private var store = OnDemandStore.shared
    @State private var draft: OnDemandSettings = OnDemandStore.shared.settings
    @State private var lastSyncedSettings: OnDemandSettings = OnDemandStore.shared.settings
    @State private var editorTarget: RuleEditorTarget?

    private var hasUnsavedChanges: Bool {
        draft != store.settings
    }

    private var validationIssues: [String] {
        draft.validate()
    }

    private var canApplyToSystem: Bool {
        guard !store.isApplying, !model.isBusy, validationIssues.isEmpty, model.systemComponentsInstalled else {
            return false
        }
        if draft.enabled { return true }
        return hasUnsavedChanges
            || store.systemStatus.isOnDemandEnabled
            || store.systemStatus.disconnectOnSleep != draft.disconnectOnSleep
    }

    private var statusBadge: (text: String, symbol: String, color: Color) {
        if store.settings.enabled && store.pausedByManualDisconnect {
            return ("因手动切换已暂停", "pause.circle.fill", .orange)
        }
        if store.systemStatus.isOnDemandEnabled {
            return ("系统按需连接生效中（\(store.systemStatus.ruleCount) 条规则）", "checkmark.circle.fill", .green)
        }
        if store.settings.enabled {
            return ("本地已配置，尚未写入系统", "exclamationmark.circle", .orange)
        }
        return ("未启用", "circle", .secondary)
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用系统级自动启停（按需连接）", isOn: $draft.enabled)
                LabeledContent("系统状态") {
                    HStack(spacing: 8) {
                        Label(statusBadge.text, systemImage: statusBadge.symbol)
                            .foregroundStyle(statusBadge.color)
                        if store.settings.enabled && store.pausedByManualDisconnect {
                            Button("恢复自动启停") {
                                Task { await store.resumeAfterManualDisconnect() }
                            }
                            .controlSize(.small)
                            .disabled(store.isApplying || model.isBusy || !model.systemComponentsInstalled)
                        }
                    }
                }
                Toggle("退出 Steer 应用时保持后台自动启停", isOn: $draft.keepActiveOnQuit)
                    .disabled(!draft.enabled)
                Toggle("Mac 休眠时自动断开", isOn: $draft.disconnectOnSleep)

                HStack(spacing: 10) {
                    Menu("套用模板") {
                        ForEach(OnDemandPreset.allCases) { preset in
                            Button(preset.title) {
                                draft.rules = preset.makeRules()
                                draft.enabled = true
                            }
                        }
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()

                    Spacer()

                    if hasUnsavedChanges {
                        Button("撤销修改") {
                            draft = store.settings
                            lastSyncedSettings = store.settings
                            store.errorMessage = nil
                        }
                        .disabled(store.isApplying)
                    }

                    Button {
                        Task { _ = await store.apply(draft) }
                    } label: {
                        if store.isApplying {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(hasUnsavedChanges || (draft.enabled && !store.systemStatus.isOnDemandEnabled) ? "应用到系统" : "重新同步到系统")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canApplyToSystem)
                }

                if !model.systemComponentsInstalled {
                    Label("请先在「网络与设置 → 系统组件」安装后台组件，再应用自动启停规则。", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                if let issue = validationIssues.first {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                if let error = store.errorMessage {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let msg = store.statusMessage, !hasUnsavedChanges {
                    Label(msg, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
            } header: {
                Text("全局自动启停")
            } footer: {
                Text("基于 macOS 原生 NetworkExtension 按需规则（NEOnDemandRule）在系统底层执行，应用本身无需定位权限（macOS 14+ 需保持系统服务「网络和无线」开启）。支持按 Wi-Fi SSID、有线以太网、DNS 服务器、DNS 搜索域、HTTP 探测 URL 与目标域名自由组合。")
            }

            Section {
                if draft.rules.isEmpty {
                    VStack(spacing: 8) {
                        Text("尚未添加规则")
                            .font(.headline)
                        Text("可点击上方「套用模板」快速生成常见场景，或点击下方「添加规则」自由组合条件。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                } else {
                    ForEach(Array(draft.rules.enumerated()), id: \.element.id) { index, rule in
                        ruleRow(rule, displayIndex: index)
                    }
                }

                HStack {
                    Button {
                        editorTarget = .add(
                            OnDemandRuleDraft(
                                name: "",
                                action: draft.rules.isEmpty ? .disconnect : .connect,
                                interfaceType: draft.rules.isEmpty ? .wiFi : .any
                            )
                        )
                    } label: {
                        Label("添加规则", systemImage: "plus")
                    }
                    Spacer()
                    if !draft.rules.isEmpty {
                        Button("清空规则", role: .destructive) {
                            draft.rules.removeAll()
                        }
                    }
                }
            } header: {
                Text("匹配规则（自上而下，命中第一条生效）")
            } footer: {
                Text("单条规则内多个条件需同时满足（AND）；SSID 为精确匹配且区分大小写（每行一个，支持含逗号/空格的名称）；DNS 服务器匹配要求当前网络的所有默认 DNS（含 IPv6 RDNSS）均在列表中。手动切换右上角 Steer 开关会暂停按需连接，防止系统立即反向接管。")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if draft == lastSyncedSettings {
                draft = store.settings
            }
            lastSyncedSettings = store.settings
            Task { await store.refreshSystemStatus() }
        }
        .onChange(of: store.settings) { latest in
            if draft == lastSyncedSettings {
                draft = latest
            }
            lastSyncedSettings = latest
        }
        .sheet(item: $editorTarget) { target in
            OnDemandRuleEditorSheet(
                rule: target.rule,
                isNew: target.isNew,
                onSave: { updated in
                    if target.isNew {
                        draft.rules.append(updated)
                    } else if let idx = draft.rules.firstIndex(where: { $0.id == updated.id }) {
                        draft.rules[idx] = updated
                    }
                    editorTarget = nil
                },
                onCancel: {
                    editorTarget = nil
                }
            )
        }
    }

    private func ruleRow(_ rule: OnDemandRuleDraft, displayIndex: Int) -> some View {
        let ruleID = rule.id
        return HStack(spacing: 10) {
            Text(String(format: "%02d", displayIndex + 1))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .leading)

            Toggle("", isOn: Binding(
                get: { draft.rules.first(where: { $0.id == ruleID })?.enabled ?? rule.enabled },
                set: { val in
                    guard let idx = draft.rules.firstIndex(where: { $0.id == ruleID }) else { return }
                    draft.rules[idx].enabled = val
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rule.displayName(index: displayIndex))
                        .fontWeight(.medium)
                        .foregroundStyle(rule.enabled ? .primary : .secondary)
                    Label(rule.action.title, systemImage: rule.action.symbol)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(rule.enabled ? rule.action.color : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((rule.enabled ? rule.action.color : Color.secondary).opacity(0.12), in: Capsule())
                }
                Text(rule.conditionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button {
                    guard let idx = draft.rules.firstIndex(where: { $0.id == ruleID }), idx > 0 else { return }
                    draft.rules.swapAt(idx, idx - 1)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(displayIndex == 0)
                .help("上移")

                Button {
                    guard let idx = draft.rules.firstIndex(where: { $0.id == ruleID }),
                          idx + 1 < draft.rules.count else { return }
                    draft.rules.swapAt(idx, idx + 1)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .disabled(displayIndex + 1 >= draft.rules.count)
                .help("下移")

                Button {
                    if let latest = draft.rules.first(where: { $0.id == ruleID }) {
                        editorTarget = .edit(latest)
                    }
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("编辑规则")

                Button(role: .destructive) {
                    draft.rules.removeAll { $0.id == ruleID }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("删除规则")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct OnDemandRuleEditorSheet: View {
    let isNew: Bool
    let onSave: (OnDemandRuleDraft) -> Void
    let onCancel: () -> Void

    @State private var rule: OnDemandRuleDraft
    @State private var ssidsText: String
    @State private var dnsServersText: String
    @State private var dnsSearchDomainsText: String
    @State private var showAdvancedConditions: Bool

    init(rule: OnDemandRuleDraft, isNew: Bool, onSave: @escaping (OnDemandRuleDraft) -> Void, onCancel: @escaping () -> Void) {
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
        _rule = State(initialValue: rule)
        _ssidsText = State(initialValue: rule.ssids.joined(separator: "\n"))
        _dnsServersText = State(initialValue: rule.dnsServers.joined(separator: ", "))
        _dnsSearchDomainsText = State(initialValue: rule.dnsSearchDomains.joined(separator: ", "))
        _showAdvancedConditions = State(initialValue: !rule.dnsServers.isEmpty || !rule.dnsSearchDomains.isEmpty || !rule.probeURL.isEmpty)
    }

    private var assembledRule: OnDemandRuleDraft {
        var copy = rule
        copy.ssids = OnDemandRuleDraft.parseSSIDs(ssidsText)
        copy.dnsServers = OnDemandRuleDraft.parseTokens(dnsServersText)
        copy.dnsSearchDomains = OnDemandRuleDraft.parseTokens(dnsSearchDomainsText)
        copy.probeURL = copy.probeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    private var issues: [String] {
        assembledRule.validate(label: rule.name.isEmpty ? "此规则" : rule.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isNew ? "添加自动启停规则" : "编辑自动启停规则")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 10)

            Form {
                Section("基本设置") {
                    TextField("规则名称（可选）", text: $rule.name)
                    Picker("命中后动作", selection: $rule.action) {
                        ForEach(OnDemandRuleDraft.Action.allCases) { act in
                            Text(act.title).tag(act)
                        }
                    }
                    Text(rule.action.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("网络接口类型", selection: $rule.interfaceType) {
                        ForEach(OnDemandRuleDraft.InterfaceType.allCases) { iface in
                            Text(iface.title).tag(iface)
                        }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Wi-Fi SSID 列表（每行一个，精确匹配，保留名称中的逗号与空格，留空不限制）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $ssidsText)
                            .font(.callout.monospaced())
                            .frame(minHeight: 56, maxHeight: 90)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator, lineWidth: 0.5))
                            .onChange(of: ssidsText) { text in
                                if !OnDemandRuleDraft.parseSSIDs(text).isEmpty && rule.interfaceType == .any {
                                    rule.interfaceType = .wiFi
                                }
                            }
                    }
                } header: {
                    Text("Wi-Fi 条件")
                }

                Section {
                    DisclosureGroup("更多系统网络条件（DNS / 搜索域 / HTTP 探测）", isExpanded: $showAdvancedConditions) {
                        TextField("DNS 服务器 IP（逗号分隔，需覆盖当前全部默认 DNS）", text: $dnsServersText)
                        TextField("DNS 搜索域（逗号分隔，如 home.arpa, corp.local）", text: $dnsSearchDomainsText)
                        TextField("探测 URL（返回 HTTP 200 命中，如 http://192.168.1.1/）", text: $rule.probeURL)
                    }
                }

                if rule.action == .evaluateConnection {
                    Section {
                        ForEach($rule.connectionRules) { $sub in
                            EvaluateConnectionRuleRow(rule: $sub) {
                                rule.connectionRules.removeAll { $0.id == sub.id }
                            }
                        }
                        Button {
                            rule.connectionRules.append(EvaluateConnectionRuleDraft())
                        } label: {
                            Label("添加域名评估项", systemImage: "plus")
                        }
                    } header: {
                        Text("按域名评估规则（NEEvaluateConnectionRule）")
                    } footer: {
                        Text("当系统连接匹配域名后缀时，按顺序评估：若指定 DNS 解析失败或探测 URL 非 200，则触发启动 Steer。")
                    }
                }

                if let first = issues.first {
                    Section {
                        Label(first, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("取消", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("确定") { onSave(assembledRule) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!issues.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 540, height: rule.action == .evaluateConnection ? 580 : 480)
    }
}

private struct EvaluateConnectionRuleRow: View {
    @Binding var rule: EvaluateConnectionRuleDraft
    let onDelete: () -> Void

    @State private var domainsText: String
    @State private var dnsText: String

    init(rule: Binding<EvaluateConnectionRuleDraft>, onDelete: @escaping () -> Void) {
        self._rule = rule
        self.onDelete = onDelete
        _domainsText = State(initialValue: rule.wrappedValue.matchDomains.joined(separator: ", "))
        _dnsText = State(initialValue: rule.wrappedValue.useDNSServers.joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("动作", selection: $rule.action) {
                    ForEach(EvaluateConnectionRuleDraft.Action.allCases) { act in
                        Text(act.title).tag(act)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                Spacer()
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
            TextField("匹配域名后缀（逗号分隔，如 intranet.example）", text: $domainsText)
                .onChange(of: domainsText) { rule.matchDomains = OnDemandRuleDraft.parseTokens($0) }
            if rule.action == .connectIfNeeded {
                TextField("评估用 DNS 服务器 IP（可选，逗号分隔）", text: $dnsText)
                    .onChange(of: dnsText) { rule.useDNSServers = OnDemandRuleDraft.parseTokens($0) }
                TextField("评估用探测 URL（可选，非 200 时启动）", text: $rule.probeURL)
            }
        }
        .padding(.vertical, 4)
    }
}
