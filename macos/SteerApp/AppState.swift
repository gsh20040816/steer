// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import CryptoKit
import Darwin
import SwiftUI

enum AppPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case subscriptions = "Subscriptions"
    case rules = "Rules"
    case dns = "DNS"
    case core = "Core"
    case diagnostics = "Diagnostics"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .subscriptions: return "arrow.down.circle"
        case .rules: return "arrow.triangle.branch"
        case .dns: return "network"
        case .diagnostics: return "stethoscope"
        case .core: return "slider.horizontal.3"
        case .settings: return "gearshape"
        }
    }
}

struct SubscriptionScope: Equatable {
    var nodes: Bool
    var rules: Bool

    init(nodes: Bool, rules: Bool) {
        self.nodes = nodes
        self.rules = rules
    }

    init(_ object: [String: JSONValue]) {
        nodes = object["auto_apply_nodes"]?.boolValue ?? true
        rules = object["auto_apply_rules"]?.boolValue ?? (object["mode"]?.stringValue == "policy")
    }

    func write(to object: inout [String: JSONValue]) {
        object["auto_apply_nodes"] = .bool(nodes)
        object["auto_apply_rules"] = .bool(rules)
        // Keep ownership of the last validated policy until a replacement succeeds.
        if rules { object["mode"] = .string("policy") }
    }

    static func selectRuleSource(_ id: String?, in values: inout [JSONValue]) {
        for index in values.indices {
            guard var object = values[index].objectValue else { continue }
            var scope = Self(object)
            let selected = id != nil && object["id"]?.stringValue == id
            guard scope.rules != selected else { continue }
            scope.rules = selected
            scope.write(to: &object)
            values[index] = .object(object)
        }
    }
}

enum RulesSubTab: String, CaseIterable, Identifiable {
    case flow = "分流图"
    case rules = "编辑规则"
    case ruleSets = "远程规则集"
    case routes = "出口与分组"
    case nodes = "节点库"
    case wireguard = "WireGuard"

    var id: String { rawValue }
}

enum DiagnosticsSubTab: String, CaseIterable, Identifiable {
    case connections = "活跃连接"
    case domain = "域名诊断"
    case network = "网络与日志"

    var id: String { rawValue }
}

enum DNSSubTab: String, CaseIterable, Identifiable {
    case flow = "分流图"
    case profiles = "服务器"
    case bootstrap = "引导与缓存"
    case hosts = "静态映射"

    var id: String { rawValue }
}

enum CoreSubTab: String, CaseIterable, Identifiable {
    case general = "常规"
    case proxies = "本地代理"
    case raw = "配置详情"

    var id: String { rawValue }
}

enum SettingsSubTab: String, CaseIterable, Identifiable {
    case autoConnect = "自动启停"
    case ip = "IP 标注"
    case system = "系统组件"

    var id: String { rawValue }
}

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    var numberValue: Double? {
        guard case let .number(value) = self else { return nil }
        return value
    }

    var arrayValue: [JSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }
}

struct WireGuardPeerStatus: Decodable, Sendable, Equatable {
    let tunnel: String
    let server: String
    let address: String?
    let error: String?
}
struct RuntimeStatus: Decodable, Sendable, Equatable {
    var wireguard: [WireGuardPeerStatus] = []
    var healthy = false
    var generationID = ""
    var intentDigest = ""
    var runtimeDigest = ""
    var error = ""
    var lastApply: RuntimeApplyRecord? = nil

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        wireguard = try container.decodeIfPresent([WireGuardPeerStatus].self, forKey:.wireguard) ?? []
        healthy = try container.decodeIfPresent(Bool.self, forKey: .healthy) ?? false
        generationID = try container.decodeIfPresent(String.self, forKey: .generationID) ?? ""
        intentDigest = try container.decodeIfPresent(String.self, forKey: .intentDigest) ?? ""
        runtimeDigest = try container.decodeIfPresent(String.self, forKey: .runtimeDigest) ?? ""
        error = try container.decodeIfPresent(String.self, forKey: .error) ?? ""
        lastApply = try container.decodeIfPresent(RuntimeApplyRecord.self, forKey: .lastApply)
    }

    enum CodingKeys: String, CodingKey {
        case wireguard
        case healthy
        case generationID = "generation_id"
        case intentDigest = "intent_digest"
        case runtimeDigest = "runtime_digest"
        case error
        case lastApply = "last_apply"
    }
}

struct RuntimeApplyRecord: Decodable, Sendable, Equatable {
    let sequence: String
    let timestamp: String?
    let result: RuntimeApplyResult

    var appliedAt: Date? {
        if let timestamp {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) {
                return date
            }
        }
        // Older records use Unix nanoseconds as their sequence. Preserve the
        // millisecond fallback, but do not interpret arbitrary sequence IDs as dates.
        guard sequence.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let value = Int64(sequence) else { return nil }
        switch sequence.count {
        case 19: return Date(timeIntervalSince1970: Double(value) / 1_000_000_000)
        case 13: return Date(timeIntervalSince1970: Double(value) / 1_000)
        default: return nil
        }
    }
}

struct RuntimeApplyResult: Decodable, Sendable, Equatable {
    let ok: Bool
    let generation: String?
    let activated: Bool?
    let restarted: Bool?
    let error: String?
}

struct OverviewCounts: Decodable, Sendable, Equatable {
    var nodes = 0
    var subscriptions = 0
    var routes = 0
    var dnsProfiles = 0
    var localProxies = 0
    var ruleSets = 0
    var rules = 0

    enum CodingKeys: String, CodingKey {
        case nodes, subscriptions, routes, rules
        case dnsProfiles = "dns_profiles"
        case localProxies = "local_proxies"
        case ruleSets = "rule_sets"
    }
}

struct OverviewIntentState: Decodable, Sendable, Equatable {
    var available = false
    var enabled = false
    var runtimeDigest = ""
    var counts = OverviewCounts()
    var validation = ValidationResult(ok: false, errors: [], warnings: [])

    init(
        available: Bool = false,
        enabled: Bool = false,
        runtimeDigest: String = "",
        counts: OverviewCounts = OverviewCounts(),
        validation: ValidationResult = ValidationResult(ok: false, errors: [], warnings: [])
    ) {
        self.available = available
        self.enabled = enabled
        self.runtimeDigest = runtimeDigest
        self.counts = counts
        self.validation = validation
    }

    enum CodingKeys: String, CodingKey {
        case available, enabled, counts, validation
        case runtimeDigest = "runtime_digest"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        runtimeDigest = try c.decodeIfPresent(String.self, forKey: .runtimeDigest) ?? ""
        counts = try c.decodeIfPresent(OverviewCounts.self, forKey: .counts) ?? OverviewCounts()
        validation = try c.decodeIfPresent(ValidationResult.self, forKey: .validation)
            ?? ValidationResult(ok: false, errors: [], warnings: [])
    }
}

struct OverviewLifecycleState: Decodable, Sendable, Equatable {
    var saved = OverviewIntentState()
    var active = RuntimeStatus()
    var pendingApply = false

    enum CodingKeys: String, CodingKey {
        case saved, active
        case pendingApply = "pending_apply"
    }
}

struct ValidationIssue: Codable, Identifiable, Sendable, Equatable {
    var dnsTab: DNSSubTab? {
        switch objectType {
        case "bootstrap": return .bootstrap
        case "dns_profile": return .profiles
        case "steer" where option == "dns_groups": return .flow
        case "steer" where option?.hasPrefix("dns_") == true || code == "INVALID_CACHE_CAPACITY": return .bootstrap
        default: return nil
        }
    }

    var id: String { "\(code):\(objectID ?? ""):\(option ?? "")" }
    let code: String
    let objectType: String?
    let objectID: String?
    let option: String?
    let message: String

    enum CodingKeys: String, CodingKey {
        case code
        case objectType = "object_type"
        case objectID = "object_id"
        case option
        case message
    }
}

struct ValidationWarningGroup: Codable, Identifiable, Sendable, Equatable {
    var id: String { "\(code):\(objectType):\(option)" }
    let code: String
    let objectType: String
    let option: String
    let count: Int
    let summary: String
    let destination: String?

    enum CodingKeys: String, CodingKey {
        case code
        case objectType = "object_type"
        case option, count, summary, destination
    }
}

struct ValidationResult: Codable, Sendable, Equatable {
    let ok: Bool
    let errors: [ValidationIssue]
    let warnings: [ValidationIssue]
    let warningGroups: [ValidationWarningGroup]

    init(ok: Bool, errors: [ValidationIssue], warnings: [ValidationIssue], warningGroups: [ValidationWarningGroup] = []) {
        self.ok = ok
        self.errors = errors
        self.warnings = warnings
        self.warningGroups = warningGroups
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decode(Bool.self, forKey: .ok)
        errors = try container.decodeIfPresent([ValidationIssue].self, forKey: .errors) ?? []
        warnings = try container.decodeIfPresent([ValidationIssue].self, forKey: .warnings) ?? []
        warningGroups = try container.decodeIfPresent([ValidationWarningGroup].self, forKey: .warningGroups) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case ok, errors, warnings
        case warningGroups = "warning_groups"
    }
}

struct RuntimeVersions {
    var helper = "—"
    var singBox = "—"
    var singBoxTags: [String] = []
    var geoVersion = "—"
    var geoRuleCount: Int? = nil
}

struct ApplyOutcome: Sendable {
    let status: RuntimeStatus
    let applied: Bool
    let revision: String
    let error: String
    let validation: ValidationResult?
    var applyResult: RuntimeApplyResult? = nil
    var updatedDocument: String? = nil
}

struct SaveOutcome: Sendable {
    let revision: String
    let validation: ValidationResult
}

struct IntentDiffChange: Codable, Sendable, Equatable, Identifiable {
    let section: String
    let action: String
    let idValue: String?
    let name: String?
    let fields: [String]

    var id: String { "\(section)-\(action)-\(idValue ?? "")-\(fields.joined(separator: ","))" }

    enum CodingKeys: String, CodingKey {
        case section, action, name, fields
        case idValue = "id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        section = try container.decodeIfPresent(String.self, forKey: .section) ?? ""
        action = try container.decodeIfPresent(String.self, forKey: .action) ?? ""
        idValue = try container.decodeIfPresent(String.self, forKey: .idValue)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        fields = try container.decodeIfPresent([String].self, forKey: .fields) ?? []
    }

    init(section: String, action: String, idValue: String? = nil, name: String? = nil, fields: [String] = []) {
        self.section = section
        self.action = action
        self.idValue = idValue
        self.name = name
        self.fields = fields
    }

    var sectionLabel: String {
        switch section {
        case "main": return "基础设置"
        case "bootstrap": return "引导 DNS"
        case "nodes": return "节点"
        case "subscriptions": return "来源"
        case "routes": return "路由"
        case "dns_profiles": return "DNS 配置"
        case "local_proxies": return "本地入口"
        case "wireguard_tunnels": return "WireGuard"
        case "rule_sets": return "远程规则集"
        case "rules": return "分流规则"
        default: return section
        }
    }

    var actionLabel: String {
        switch action {
        case "added": return "新增"
        case "removed": return "删除"
        case "modified": return "修改"
        case "reordered": return "重排顺序"
        default: return action
        }
    }

    var fieldsSummary: String {
        fields.map { field in
            switch field {
            case "enabled": return "启用状态"
            case "log_level": return "日志级别"
            case "probe_urls": return "测试网址"
            case "dns_cache": return "DNS 缓存"
            case "dns_groups": return "DNS 解析组与查询出口"
            case "selector_autos": return "出口组智能切换"
            case "default_interface": return "默认出口网卡"
            case "infra_domains": return "基础设施域名"
            case "bypass": return "内核旁路"
            case "protocol": return "协议"
            case "server": return "服务器"
            case "strategy": return "解析策略"
            case "name": return "名称"
            case "type": return "类型"
            case "domain_strategy": return "域名解析策略"
            case "credentials": return "凭据"
            case "transport": return "传输层"
            case "tls": return "TLS"
            case "mode": return "订阅模式"
            case "format": return "规则集格式"
            case "url": return "订阅地址"
            case "download_route": return "下载出口"
            case "auto_apply_nodes": return "自动应用节点"
            case "auto_apply_rules": return "自动应用规则"
            case "update_interval": return "更新周期"
            case "kind": return "路由类型"
            case "tunnel": return "隧道"
            case "nodes": return "候选节点"
            case "udp_nodes": return "UDP 节点"
            case "detour": return "前置代理"
            case "listen": return "监听地址"
            case "interface": return "接口参数"
            case "endpoint_strategy": return "Endpoint 解析"
            case "peers": return "Peer 列表"
            case "remote_access": return "远端访问"
            case "dns_profile": return "DNS 配置"
            case "route": return "目标路由"
            case "match": return "匹配条件"
            default: return field
            }
        }.joined(separator: "、")
    }
}

struct IntentDiffPayload: Codable, Sendable, Equatable {
    let hasActive: Bool
    let hasChanges: Bool
    let willRestart: Bool
    let hotSwitchOnly: Bool
    let changes: [IntentDiffChange]

    static let empty = IntentDiffPayload(hasActive: false, hasChanges: false, willRestart: false, hotSwitchOnly: false, changes: [])

    enum CodingKeys: String, CodingKey {
        case changes
        case hasActive = "has_active"
        case hasChanges = "has_changes"
        case willRestart = "will_restart"
        case hotSwitchOnly = "hot_switch_only"
    }

    init(hasActive: Bool, hasChanges: Bool, willRestart: Bool, hotSwitchOnly: Bool, changes: [IntentDiffChange]) {
        self.hasActive = hasActive
        self.hasChanges = hasChanges
        self.willRestart = willRestart
        self.hotSwitchOnly = hotSwitchOnly
        self.changes = changes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasActive = try container.decodeIfPresent(Bool.self, forKey: .hasActive) ?? false
        hasChanges = try container.decodeIfPresent(Bool.self, forKey: .hasChanges) ?? false
        willRestart = try container.decodeIfPresent(Bool.self, forKey: .willRestart) ?? false
        hotSwitchOnly = try container.decodeIfPresent(Bool.self, forKey: .hotSwitchOnly) ?? false
        changes = try container.decodeIfPresent([IntentDiffChange].self, forKey: .changes) ?? []
    }

    var conciseSummary: String {
        if !hasChanges {
            return hasActive ? "当前草稿与运行中配置一致" : "当前修改与已保存配置一致"
        }
        let mode = !hasActive
            ? "未连接，保存后将在下次启动时生效"
            : (willRestart ? "将重启核心" : (hotSwitchOnly ? "热切换（无需重启）" : "将应用变更"))
        let grouped = Dictionary(grouping: changes, by: \.sectionLabel)
        let orderedLabels = ["基础设置", "引导 DNS", "路由", "分流规则", "远程规则集", "节点", "DNS 配置", "来源", "本地入口", "WireGuard"]
        var parts: [String] = []
        for label in orderedLabels {
            guard let items = grouped[label], !items.isEmpty else { continue }
            parts.append("\(label) \(items.count) 项")
        }
        if parts.isEmpty {
            return mode
        }
        return "\(mode)：" + parts.joined(separator: "、")
    }
}

struct ConfigurationSnapshot: Sendable {
    let document: String
    let revision: String
}

enum DraftConflictOperation: Sendable, Equatable {
    case save
    case apply
}

struct DraftRevisionConflict: Sendable {
    let currentRevision: String
    let operation: DraftConflictOperation
}

struct IncomingSubscriptionImport: Identifiable, Sendable, Equatable {
    struct ParseError: Error, Sendable, Equatable {
        let message: String
    }

    var id: String { "\(url)|\(mode)|\(suggestedName)" }
    let url: String
    let host: String
    let suggestedName: String
    let mode: String // "policy" or "nodes"
    var matchedExistingID: String?
    var matchedExistingName: String?

    static func parse(_ incoming: URL) -> Result<IncomingSubscriptionImport, ParseError> {
        guard let scheme = incoming.scheme?.lowercased(), scheme == "steer" else {
            return .failure(ParseError(message: "不支持的导入协议；仅支持 steer:// 订阅导入链接"))
        }
        guard let components = URLComponents(url: incoming, resolvingAgainstBaseURL: false) else {
            return .failure(ParseError(message: "无法解析 steer:// 导入链接"))
        }
        let hostAction = (components.host ?? "").lowercased()
        let pathAction = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let action = hostAction.isEmpty ? pathAction : hostAction
        guard ["import", "import-subscription", "install-config"].contains(action) else {
            return .failure(ParseError(message: "不支持的 steer:// 操作：\(action.isEmpty ? "空" : action)"))
        }

        let items = components.queryItems ?? []
        func queryValue(_ names: [String]) -> String? {
            items.first(where: { names.contains($0.name.lowercased()) })?.value
        }

        guard let rawTarget = queryValue(["url", "config", "src"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTarget.isEmpty else {
            return .failure(ParseError(message: "导入链接缺少订阅地址参数 url"))
        }
        guard !rawTarget.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let targetComponents = URLComponents(string: rawTarget),
              let targetScheme = targetComponents.scheme?.lowercased(),
              targetScheme == "http" || targetScheme == "https",
              let targetHost = targetComponents.host, !targetHost.isEmpty,
              targetComponents.fragment == nil else {
            return .failure(ParseError(message: "订阅地址必须是合法的 HTTP 或 HTTPS 链接（且不含锚点或控制字符）"))
        }

        let rawMode = queryValue(["mode", "type"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let resolvedMode: String
        switch rawMode {
        case "policy", "full":
            resolvedMode = "policy"
        case "nodes", "node":
            resolvedMode = "nodes"
        case "":
            let lowerPath = targetComponents.path.lowercased()
            if lowerPath.hasSuffix("full.json")
                || lowerPath.hasSuffix("full-config.json")
                || lowerPath.hasSuffix("steer.json")
                || lowerPath.hasSuffix("policy.json") {
                resolvedMode = "policy"
            } else {
                resolvedMode = "nodes"
            }
        default:
            return .failure(ParseError(message: "不支持的订阅导入模式：\(rawMode)"))
        }

        let rawName = (queryValue(["name", "title"]) ?? components.fragment ?? "")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedName = String((rawName.isEmpty ? targetHost : rawName).prefix(120))

        return .success(IncomingSubscriptionImport(
            url: rawTarget,
            host: targetHost,
            suggestedName: cleanedName,
            mode: resolvedMode,
            matchedExistingID: nil,
            matchedExistingName: nil
        ))
    }
}

enum DraftGuardAction: Sendable, Equatable {
    case reload
    case installSystemComponents
    case terminate

    var title: String {
        switch self {
        case .reload: return "重新载入前处理未保存修改"
        case .installSystemComponents: return "安装或修复前处理未保存修改"
        case .terminate: return "退出前处理未保存修改"
        }
    }

    var explanation: String {
        switch self {
        case .reload:
            return "选择保存会先保存当前工作副本再重新载入；选择丢弃会载入已保存配置。"
        case .installSystemComponents:
            return "选择保存会在继续前保存当前工作副本；选择丢弃会在安装完成后重新载入已保存配置。"
        case .terminate:
            return "选择保存会在保存成功后退出；选择丢弃会直接退出。取消不会改变任何配置。"
        }
    }
}

enum DraftGuardDecision: Sendable, Equatable {
    case save
    case discard
    case cancel
}

struct ProbeLatestResult: Decodable, Sendable, Identifiable {
    let scope: String
    let objectID: String?
    let kind: String
    let testedAt: String
    let ok: Bool
    let stale: Bool
    let summary: String
    let metricValue: Double?
    let errorSummary: String

    var id: String { scope == "overview" ? "overview:\(kind)" : "\(scope):\(objectID ?? ""):\(kind)" }

    enum CodingKeys: String, CodingKey {
        case scope, kind, ok, stale, summary
        case objectID = "object_id"
        case testedAt = "tested_at"
        case errorSummary = "error_summary"
        case metricValue = "metric_value"
    }

    init(
        scope: String, objectID: String?, kind: String, testedAt: String,
        ok: Bool, stale: Bool, summary: String, errorSummary: String, metricValue: Double? = nil
    ) {
        self.scope = scope
        self.objectID = objectID
        self.kind = kind
        self.testedAt = testedAt
        self.ok = ok
        self.stale = stale
        self.summary = summary
        self.metricValue = metricValue
        self.errorSummary = errorSummary
    }

    var localizedTestedAt: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: testedAt) ?? ISO8601DateFormatter().date(from: testedAt)
        guard let date else { return "时间未知" }
        return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }

}

enum NodeDisplaySorting {
    static func metric(_ result: ProbeLatestResult?, mode: String) -> Double? {
        guard let result, result.scope == "nodes", result.kind == mode,
              result.ok, !result.stale else { return nil }
        guard let value = result.metricValue, value.isFinite, value >= 0 else { return nil }
        return value
    }

    static func sortedIDs(
        _ originalIDs: [String], mode: String, direction: String,
        latestResults: [ProbeLatestResult]
    ) -> [String] {
        guard mode != "default" else { return originalIDs }
        var results: [String: ProbeLatestResult] = [:]
        for result in latestResults where result.scope == "nodes" && result.kind == mode {
            if let objectID = result.objectID { results[objectID] = result }
        }
        let contract = SteerUISpec.contract.nodeDisplaySorting
        let goodDirection = mode == "connect" ? contract.connectDirection : contract.downloadDirection
        let metricDirection = direction == "worst_first"
            ? (goodDirection == "ascending" ? "descending" : "ascending")
            : goodDirection
        return originalIDs.enumerated().map { index, id in
            (id: id, index: index, metric: metric(results[id], mode: mode))
        }.sorted { left, right in
            switch (left.metric, right.metric) {
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return left.index < right.index
            case let (.some(leftMetric), .some(rightMetric)):
                if leftMetric == rightMetric { return left.index < right.index }
                return metricDirection == "ascending" ? leftMetric < rightMetric : leftMetric > rightMetric
            }
        }.map(\.id)
    }
}

struct ProbeLatestPresentation: Identifiable, Sendable {
    let id: String
    let text: String
    let compact: String
    let ok: Bool
    let stale: Bool
}

struct ProbeDiagnostics: Decodable, Sendable {
    let dnsCapture: DNSCaptureDiagnostic?
    let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case warnings
        case dnsCapture = "dns_capture"
    }

    static let empty = ProbeDiagnostics(dnsCapture: nil, warnings: [])
}

struct ProbeLatestResults: Decodable, Sendable {
    let latestResults: [ProbeLatestResult]
    let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case latestResults = "latest_results"
        case warnings
    }

    static let empty = ProbeLatestResults(latestResults: [], warnings: [])
}

struct DNSCaptureDiagnostic: Decodable, Sendable {
    let mode: String
    let activeGeneration: String?
    let configured: Bool
    let detail: String

    enum CodingKeys: String, CodingKey {
        case mode, configured, detail
        case activeGeneration = "active_generation"
    }
}

struct SubscriptionFailure: Decodable, Sendable {
    let at: String?
    let summary: String
}

struct SubscriptionReference: Decodable, Sendable, Identifiable {
    let objectType: String
    let id: String
    let name: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case objectType = "object_type"
    }
}

struct SubscriptionStaleNode: Decodable, Sendable, Identifiable {
    let id: String
    let name: String?
    let referencedBy: [SubscriptionReference]

    enum CodingKeys: String, CodingKey {
        case id, name
        case referencedBy = "referenced_by"
    }
}

struct SubscriptionDownloadOption: Identifiable, Equatable {
    let id: String
    let label: String
    let requiresConnection: Bool
}

struct SubscriptionRuntimeStatus: Decodable, Identifiable, Sendable {
    let automaticRoute: String?
    let id: String
    let name: String?
    let url: String
    let enabled: Bool
    let mode: String
    let updateInterval: String?
    let neverFetched: Bool
    let lastSuccess: String?
    let lastFailure: SubscriptionFailure?
    let nodeCount: Int
    let routeCount: Int
    let ruleSetCount: Int
    let ruleCount: Int
    let current: Int
    let added: Int
    let skipped: Int
    let stale: [SubscriptionStaleNode]

    enum CodingKeys: String, CodingKey {
        case id, name, url, enabled, mode, current, added, skipped, stale
        case updateInterval = "update_interval"
        case automaticRoute = "automatic_route"
        case neverFetched = "never_fetched"
        case lastSuccess = "last_success"
        case lastFailure = "last_failure"
        case nodeCount = "node_count"
        case routeCount = "route_count"
        case ruleSetCount = "rule_set_count"
        case ruleCount = "rule_count"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        url = try container.decode(String.self, forKey: .url)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        let rawMode = try container.decodeIfPresent(String.self, forKey: .mode) ?? ""
        mode = rawMode.isEmpty ? "nodes" : rawMode
        updateInterval = try container.decodeIfPresent(String.self, forKey: .updateInterval)
        automaticRoute = try container.decodeIfPresent(String.self, forKey: .automaticRoute)
        neverFetched = try container.decodeIfPresent(Bool.self, forKey: .neverFetched) ?? true
        lastSuccess = try container.decodeIfPresent(String.self, forKey: .lastSuccess)
        lastFailure = try container.decodeIfPresent(SubscriptionFailure.self, forKey: .lastFailure)
        nodeCount = try container.decodeIfPresent(Int.self, forKey: .nodeCount) ?? 0
        routeCount = try container.decodeIfPresent(Int.self, forKey: .routeCount) ?? 0
        ruleSetCount = try container.decodeIfPresent(Int.self, forKey: .ruleSetCount) ?? 0
        ruleCount = try container.decodeIfPresent(Int.self, forKey: .ruleCount) ?? 0
        current = try container.decodeIfPresent(Int.self, forKey: .current) ?? 0
        added = try container.decodeIfPresent(Int.self, forKey: .added) ?? 0
        skipped = try container.decodeIfPresent(Int.self, forKey: .skipped) ?? 0
        stale = try container.decodeIfPresent([SubscriptionStaleNode].self, forKey: .stale) ?? []
    }

    var isPolicyMode: Bool { mode == "policy" }

    var policySummary: String? {
        guard isPolicyMode else { return nil }
        return "\(routeCount) 路由 · \(ruleSetCount) 规则集 · \(ruleCount) 规则"
    }

    var stateLabel: String {
        if !enabled { return "已停用" }
        if lastFailureIsLatest {
            return neverFetched ? "抓取失败" : "最近失败"
        }
        if neverFetched { return "未抓取" }
        if skipped > 0 { return "成功 · 跳过 \(skipped)" }
        return "成功"
    }

    var inventorySummary: String {
        "新增 \(added) · 当前 \(current) · 已失效 \(stale.count) · 已跳过 \(skipped)"
    }

    // Go emits RFC3339Nano. Compare the fractional digits as well, even
    // when an old failure and a subsequent retry share the same second.
    private static func timestamp(_ text: String) -> (Date, Int)? {
        let parts = text.split(separator: ".", maxSplits: 1)
        guard let first = parts.first else { return nil }
        var whole = String(first)
        var nanos = 0
        if parts.count == 2 {
            let digits = parts[1].prefix(while: { $0.isNumber })
            guard (1...9).contains(digits.count),
                  let fraction = Int(digits + String(repeating: "0", count: 9 - digits.count)) else { return nil }
            nanos = fraction
            whole += parts[1].dropFirst(digits.count)
        }
        guard let second = ISO8601DateFormatter().date(from: whole) else { return nil }
        return (second, nanos)
    }

    var lastSuccessLabel: String? {
        guard let lastSuccess, let (date, _) = Self.timestamp(lastSuccess) else { return nil }
        let format = DateFormatter()
        format.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M月d日 HH:mm"
        return format.string(from: date)
    }

    var lastFailureIsLatest: Bool {
        guard let failure = lastFailure else { return false }
        guard let success = lastSuccess, let failureAt = failure.at,
              let successDate = Self.timestamp(success),
              let failureDate = Self.timestamp(failureAt) else { return true }
        return failureDate > successDate
    }

    var failureHint: String? {
        guard lastFailureIsLatest, let summary = lastFailure?.summary else { return nil }
        switch summary {
        case "subscription request timed out": return "连接超时，检查网络后重试"
        case "subscription download failed": return "下载失败，请检查网络和订阅地址"
        case "subscription contains no valid nodes": return "未找到可用节点，请检查来源格式；Mihomo 需要包含 proxies 节点"
        case "policy subscription requires a sing-box policy document": return "规则仅支持 sing-box 完整策略。导入 Mihomo 请只勾选「自动应用节点」。"
        case "subscription URL is invalid": return "请检查订阅地址"
        case "subscription update interval is invalid": return "请检查更新间隔"
        case "subscription server returned HTTP 401", "subscription server returned HTTP 403": return "无权访问，请检查订阅链接是否过期"
        default: return summary
        }
    }
}

/// One stored subscription node as returned by the subscription node read
/// interface. Subscription nodes are not part of the configuration document:
/// they are shown read-only and never written into a draft. `manualCopy` is
/// the shared "Copy to my nodes" result without an ID.
struct SubscriptionNode: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let object: [String: JSONValue]
    let manualCopy: [String: JSONValue]?

    var enabled: Bool { object["enabled"]?.boolValue ?? true }
    var pinnedStale: Bool { object["pinned_stale"]?.boolValue ?? false }

    init(from decoder: Decoder) throws {
        var object = try [String: JSONValue](from: decoder)
        let copy = object.removeValue(forKey: SteerUISpec.contract.subscriptionNodes.manualCopyField)
        guard let id = object["id"]?.stringValue, !id.isEmpty else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "subscription node without an ID"
            ))
        }
        self.id = id
        self.object = object
        manualCopy = copy?.objectValue
    }
}

struct SubscriptionNodeGroup: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let nodes: [SubscriptionNode]
}

struct SubscriptionNodeInventory: Decodable, Sendable, Equatable {
    let subscriptions: [SubscriptionNodeGroup]

    static let empty = SubscriptionNodeInventory(subscriptions: [])

    func node(subscriptionID: String, nodeID: String) -> SubscriptionNode? {
        subscriptions.first { $0.id == subscriptionID }?.nodes.first { $0.id == nodeID }
    }
}

private struct SubscriptionStatusResponse: Decodable {
    let ok: Bool
    let subscriptions: [SubscriptionRuntimeStatus]
}

private struct GeoCatalogResponse: Decodable {
    let kind: String
    let names: [String]
}

private struct GeoManifestSummary: Decodable {
    struct Upstream: Decodable { let version: String }
    let upstream: Upstream
    let rules: [JSONValue]
}

struct SystemComponentFact: Identifiable, Sendable, Equatable {
    enum State: String, Sendable {
        case ready
        case missing
        case outdated
        case inactive
        case invalid
    }

    let id: String
    let label: String
    let path: String
    let state: State
    let detail: String
    let requiredForInstallation: Bool

    init(
        id: String,
        label: String,
        path: String,
        state: State,
        detail: String,
        requiredForInstallation: Bool = true
    ) {
        self.id = id
        self.label = label
        self.path = path
        self.state = state
        self.detail = detail
        self.requiredForInstallation = requiredForInstallation
    }

    var ready: Bool { state == .ready }
}

struct SystemComponentsStatus: Sendable {
    let installed: Bool
    let embeddedInstallerAvailable: Bool
    let embeddedUninstallerAvailable: Bool
    let updateAvailable: Bool
    let hasInstalledArtifacts: Bool
    let facts: [SystemComponentFact]

    init(
        installed: Bool,
        embeddedInstallerAvailable: Bool,
        updateAvailable: Bool,
        embeddedUninstallerAvailable: Bool = false,
        hasInstalledArtifacts: Bool? = nil,
        facts: [SystemComponentFact] = []
    ) {
        self.installed = installed
        self.embeddedInstallerAvailable = embeddedInstallerAvailable
        self.embeddedUninstallerAvailable = embeddedUninstallerAvailable
        self.updateAvailable = updateAvailable
        self.hasInstalledArtifacts = hasInstalledArtifacts ?? installed
        self.facts = facts
    }

    init(
        facts: [SystemComponentFact],
        embeddedInstallerAvailable: Bool,
        embeddedUninstallerAvailable: Bool,
        hasInstalledArtifacts: Bool
    ) {
        self.facts = facts
        let installationFacts = facts.filter(\.requiredForInstallation)
        self.installed = !installationFacts.isEmpty && installationFacts.allSatisfy(\.ready)
        self.embeddedInstallerAvailable = embeddedInstallerAvailable
        self.embeddedUninstallerAvailable = embeddedUninstallerAvailable
        self.updateAvailable = facts.contains { $0.state == .outdated }
        self.hasInstalledArtifacts = hasInstalledArtifacts
    }

    var issues: [SystemComponentFact] { facts.filter { $0.requiredForInstallation && !$0.ready } }
}

private struct ControlResponse: Decodable {
    let ok: Bool
    let status: RuntimeStatus?
    let saved: Bool?
    let applied: Bool?
    let revision: String?
    let payload: JSONValue?
    let validation: ValidationResult?
    let applyResult: RuntimeApplyResult?
    let telemetry: TelemetrySnapshot?
    let errorCode: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, status, saved, applied, revision, payload, validation, telemetry, error
        case applyResult = "apply_result"
        case errorCode = "error_code"
    }
}

indirect enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        self = .number(try container.decode(Double.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

enum RuleDraftPolicy {
    static let matchKeys = ["allowed_ips", "rule_set",
        "inbound", "domain_match", "ip_match", "source_ip_cidr", "source_mac_address",
        "network", "protocol", "port", "port_range",
    ]

    static func isDefault(_ object: [String: JSONValue]) -> Bool {
        object["default"]?.boolValue == true
    }

    static func replacement(
        for existing: [String: JSONValue],
        proposed: [String: JSONValue]
    ) -> [String: JSONValue] {
        guard isDefault(existing) else {
            var ordinary = proposed
            ordinary["default"] = .bool(false)
            return ordinary
        }

        var pinned = existing
        for key in ["name", "dns_profile", "route"] {
            if let value = proposed[key] {
                pinned[key] = value
            } else {
                pinned.removeValue(forKey: key)
            }
        }
        pinned["enabled"] = .bool(true)
        pinned["default"] = .bool(true)
        for key in matchKeys { pinned.removeValue(forKey: key) }
        return pinned
    }
}

enum RouteNodePool {
    static let udpPreferredProtocols: Set<String> = ["hysteria2", "hysteria", "tuic", "shadowsocks"]

    static func primaryNodeIDs(in object: [String: JSONValue]) -> [String] {
        let array = (object["nodes"]?.arrayValue ?? [])
            .compactMap(\.stringValue)
            .filter { !$0.isEmpty }
        if !array.isEmpty {
            return uniquePreservingOrder(array)
        }
        if let single = object["node"]?.stringValue, !single.isEmpty {
            return [single]
        }
        return []
    }

    static func udpNodeIDs(in object: [String: JSONValue]) -> [String] {
        let array = (object["udp_nodes"]?.arrayValue ?? [])
            .compactMap(\.stringValue)
            .filter { !$0.isEmpty }
        if !array.isEmpty {
            return uniquePreservingOrder(array)
        }
        if let single = object["udp_node"]?.stringValue, !single.isEmpty {
            return [single]
        }
        return []
    }

    static func shouldAutoEnableUDP(protocolType: String) -> Bool {
        udpPreferredProtocols.contains(protocolType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func normalize(
        _ object: inout [String: JSONValue],
        primaryIDs: [String],
        udpSelection: Set<String>,
        externalLegacyUDPNodeID: String? = nil
    ) {
        let primary = uniquePreservingOrder(primaryIDs.filter { !$0.isEmpty })
        object.removeValue(forKey: "node")
        object.removeValue(forKey: "nodes")
        if primary.count == 1 {
            object["node"] = .string(primary[0])
        } else if primary.count > 1 {
            object["nodes"] = .array(primary.map(JSONValue.string))
        }

        let orderedPoolUDP = primary.filter { udpSelection.contains($0) }
        object.removeValue(forKey: "udp_node")
        object.removeValue(forKey: "udp_nodes")
        if orderedPoolUDP.count == 1 {
            object["udp_node"] = .string(orderedPoolUDP[0])
        } else if orderedPoolUDP.count > 1 {
            object["udp_nodes"] = .array(orderedPoolUDP.map(JSONValue.string))
        } else if let legacy = externalLegacyUDPNodeID, !legacy.isEmpty, !primary.contains(legacy) {
            object["udp_node"] = .string(legacy)
        }
    }

    static func normalizeStoredRouteObject(_ object: inout [String: JSONValue]) {
        if object["kind"]?.stringValue != "selector" {
            object.removeValue(forKey: "members")
        }
        guard object["kind"]?.stringValue == "single" else {
            object.removeValue(forKey: "node")
            object.removeValue(forKey: "nodes")
            object.removeValue(forKey: "udp_node")
            object.removeValue(forKey: "udp_nodes")
            object.removeValue(forKey: "selection")
            object.removeValue(forKey: "detour")
            return
        }
        let primary = primaryNodeIDs(in: object)
        let udp = udpNodeIDs(in: object)
        let primarySet = Set(primary)
        let poolUDPSet = Set(udp.filter { primarySet.contains($0) })
        let legacyExternal = poolUDPSet.isEmpty ? udp.first(where: { !primarySet.contains($0) }) : nil
        normalize(&object, primaryIDs: primary, udpSelection: poolUDPSet, externalLegacyUDPNodeID: legacyExternal)
    }

    private static func uniquePreservingOrder(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

struct NodeImportResult: Decodable, Sendable {
    let nodes: [JSONValue]
    let skipped: Int
    let skippedReasons: [NodeImportSkippedReason]

    enum CodingKeys: String, CodingKey {
        case nodes, skipped
        case skippedReasons = "skipped_reasons"
    }

    init(nodes: [JSONValue], skipped: Int, skippedReasons: [NodeImportSkippedReason] = []) {
        self.nodes = nodes
        self.skipped = skipped
        self.skippedReasons = skippedReasons
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nodes = try container.decode([JSONValue].self, forKey: .nodes)
        skipped = try container.decode(Int.self, forKey: .skipped)
        skippedReasons = try container.decodeIfPresent(
            [NodeImportSkippedReason].self,
            forKey: .skippedReasons
        ) ?? []
    }
}

private struct NodeExportResult: Decodable {
    let uri: String
}

struct NodeImportSkippedReason: Decodable, Sendable {
    let scheme: String?
    let code: String
    let parameter: String?
    let detail: String

    enum CodingKeys: String, CodingKey {
        case scheme, code, parameter, detail
    }
}

struct NodeImportPreviewItem: Identifiable {
    let id = UUID()
    var selected = true
    var name: String
    let protocolName: String
    let server: String
    let port: Int
    let tlsVerification: String
    fileprivate let sourceObject: [String: JSONValue]

    init?(value: JSONValue) {
        guard let object = value.objectValue else { return nil }
        sourceObject = object
        name = object["name"]?.stringValue ?? ""
        protocolName = object["type"]?.stringValue ?? "unknown"
        server = object["server"]?.stringValue ?? ""
        port = Int(object["server_port"]?.numberValue ?? 0)

        let tlsProtocols = Set([
            "trojan", "hysteria", "hysteria2", "tuic", "shadowtls", "anytls", "naive", "naive+https",
        ])
        let security = object["security"]?.stringValue ?? ""
        let usesTLS = tlsProtocols.contains(protocolName)
            || ["tls", "reality"].contains(security)
            || object["tls_server_name"]?.stringValue?.isEmpty == false
            || object["reality_public_key"]?.stringValue?.isEmpty == false
            || object["alpn"]?.arrayValue?.isEmpty == false
        if usesTLS {
            tlsVerification = object["insecure"]?.boolValue == true ? "跳过证书验证" : "验证证书"
        } else {
            tlsVerification = "不适用"
        }
    }

    fileprivate func importedObject() -> [String: JSONValue] {
        var object = sourceObject
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            object.removeValue(forKey: "name")
        } else {
            object["name"] = .string(trimmedName)
        }
        object["id"] = .string(SteerUISpec.generatedID(for: "nodes"))
        return object
    }
}

struct NodeImportPreview {
    var items: [NodeImportPreviewItem]
    let skipped: Int
    let skippedReasons: [NodeImportSkippedReason]

    init(items: [NodeImportPreviewItem], skipped: Int, skippedReasons: [NodeImportSkippedReason] = []) {
        self.items = items
        self.skipped = skipped
        self.skippedReasons = skippedReasons
    }

    var skippedSummary: String? {
        skipped == 0 ? nil : "已跳过 \(skipped) 个无法识别或字段不完整的条目"
    }
}

enum BackendClientError: LocalizedError {
    case helperUnavailable
    case invalidResponse
    case validationFailed(ValidationResult)
    case revisionConflict(currentRevision: String)
    case processFailed(String)
    case subscriptionOperationFailed(code: String, detail: String, validation: ValidationResult?)

    var errorDescription: String? {
        switch self {
        case .helperUnavailable:
            return "未安装 Steer 系统组件；请在“网络与设置 → 系统组件”完成首次安装。"
        case .invalidResponse:
            return "Steer 服务返回了无法识别的信息。"
        case .validationFailed:
            return "配置校验失败，未保存也未应用。"
        case .revisionConflict:
            return "服务器配置已在其他操作中更新；请先处理配置冲突。"
        case let .processFailed(message):
            return message
        case let .subscriptionOperationFailed(code, detail, _):
            // Route names need the draft; AppModel fills them in for
            // NODE_STILL_REFERENCED. Without them the backend message is shown.
            return SteerUISpec.subscriptionNodeErrorText(code: code, fallback: detail)
        }
    }
}

protocol BackendClient: Sendable {
    func componentStatus() async -> SystemComponentsStatus
    func installSystemComponents() async throws
    func uninstallSystemComponents(removeUserData: Bool) async throws
    func validate(document: String) async throws -> ValidationResult
    func loadConfiguration() async throws -> ConfigurationSnapshot
    func save(document: String, expectedRevision: String) async throws -> SaveOutcome
    func apply(document: String, expectedRevision: String) async throws -> ApplyOutcome
    func setEnabled(_ enabled: Bool) async throws -> (ApplyOutcome, ConfigurationSnapshot)
    func status() async throws -> RuntimeStatus
    func overviewState() async throws -> OverviewLifecycleState
    func diff(document: String?) async throws -> IntentDiffPayload
    func logs() async throws -> String
    func clearLogs() async throws
    func versions() async throws -> RuntimeVersions
    func parseWireGuard(document: String) async throws -> WireGuardImportResult
    func parseNodes(document: String) async throws -> NodeImportResult
    func exportNode(node: JSONValue) async throws -> String
    func probe(kind: String, nodeID: String?, routeID: String?, download: Bool) async throws -> ProbeLatestResult
    func diagnostics() async throws -> ProbeDiagnostics
    func probeResults() async throws -> ProbeLatestResults
    func subscriptionStatuses() async throws -> [SubscriptionRuntimeStatus]
    func updateSubscription(id: String) async throws
    func cleanSubscription(id: String, nodeID: String) async throws
    func subscriptionNodes() async throws -> SubscriptionNodeInventory
    func setSubscriptionNodeEnabled(subscriptionID: String, nodeID: String, enabled: Bool) async throws -> SubscriptionNodeInventory
    func geoCatalog(kind: String) async throws -> [String]
}

extension BackendClient {
    func clearLogs() async throws {}
}

struct HelperBackendClient: BackendClient {
    private static let installedHelperPath = "/usr/local/libexec/steer/steer-macos"
    private static let configurationPath = "/Library/Application Support/Steer/config/config.json"
    private static let runtimePlistPath = "/Library/LaunchDaemons/com.steer.steer.plist"
    private static let controlPlistPath = "/Library/LaunchDaemons/com.steer.steer.control.plist"
    private static let subscriptionPlistPath = "/Library/LaunchDaemons/com.steer.steer.subscription.plist"
    private static let installedSingBoxPath = "/usr/local/libexec/steer/sing-box"
    private static let geoManifestPath = "/Library/Application Support/Steer/geodata-seed/manifest.json"
    private static let controlSocketPath = "/var/run/steer/control.sock"

    private let validationHelperURL: URL

    init(helperURL: URL? = nil) {
        validationHelperURL = helperURL
            ?? Self.embeddedInstallerResource("steer-macos")
            ?? URL(fileURLWithPath: Self.installedHelperPath)
    }

    func componentStatus() async -> SystemComponentsStatus {
        let fileManager = FileManager.default
        let savedEnabled = Self.savedConfigurationEnabled()
        let embeddedHelper = Self.embeddedInstallerResource("steer-macos")
        let installerAvailable = embeddedInstallerURL.map {
            fileManager.isExecutableFile(atPath: $0.path)
        } ?? false
        let uninstallerAvailable = embeddedUninstallerURL.map {
            fileManager.isExecutableFile(atPath: $0.path)
        } ?? false

        var facts = [
            Self.fileFact(id: "helper", label: "Steer 管理程序", path: Self.installedHelperPath, executable: true),
            Self.fileFact(id: "sing_box", label: "sing-box 核心", path: Self.installedSingBoxPath, executable: true),
            Self.fileFact(id: "runtime_plist", label: "核心运行服务配置", path: Self.runtimePlistPath),
            Self.fileFact(id: "control_plist", label: "控制服务配置", path: Self.controlPlistPath),
            Self.fileFact(id: "subscription_plist", label: "订阅服务配置", path: Self.subscriptionPlistPath),
            Self.fileFact(id: "config", label: "系统配置文件", path: Self.configurationPath, readable: true),
            Self.fileFact(id: "geo_seed", label: "Geo 规则数据清单", path: Self.geoManifestPath),
        ]

        if let embeddedHelper {
            await Self.markVersionMismatch(
                in: &facts, id: "helper", installed: URL(fileURLWithPath: Self.installedHelperPath), embedded: embeddedHelper
            )
        }
        if let embeddedSingBox = Self.embeddedInstallerResource("sing-box") {
            await Self.markVersionMismatch(
                in: &facts, id: "sing_box", installed: URL(fileURLWithPath: Self.installedSingBoxPath), embedded: embeddedSingBox
            )
        }
        for (id, installedPath, resourceName) in [
            ("runtime_plist", Self.runtimePlistPath, "com.steer.steer.plist"),
            ("control_plist", Self.controlPlistPath, "com.steer.steer.control.plist"),
            ("subscription_plist", Self.subscriptionPlistPath, "com.steer.steer.subscription.plist"),
        ] {
            Self.markPayloadMismatch(in: &facts, id: id, installedPath: installedPath, embedded: Self.embeddedInstallerResource(resourceName))
        }
        Self.markPayloadMismatch(
            in: &facts, id: "geo_seed", installedPath: Self.geoManifestPath,
            embedded: Bundle.main.resourceURL?.appendingPathComponent("geodata-seed/manifest.json")
        )

        facts.append(await Self.serviceFact(
            id: "runtime_service",
            label: "核心运行守护服务",
            launchdLabel: "com.steer.steer",
            requiredForInstallation: false,
            inactiveDetail: savedEnabled == false ? "按停用配置未加载" : "未加载"
        ))
        facts.append(await Self.serviceFact(id: "control_service", label: "控制守护服务", launchdLabel: "com.steer.steer.control"))
        facts.append(await Self.serviceFact(id: "subscription_service", label: "订阅更新守护服务", launchdLabel: "com.steer.steer.subscription"))
        facts.append(Self.socketFact())

        let programPaths = [
            Self.installedHelperPath, Self.installedSingBoxPath, Self.runtimePlistPath,
            Self.controlPlistPath, Self.subscriptionPlistPath, Self.geoManifestPath, Self.controlSocketPath,
        ]
        let hasArtifacts = programPaths.contains { fileManager.fileExists(atPath: $0) }
        return SystemComponentsStatus(
            facts: facts,
            embeddedInstallerAvailable: installerAvailable,
            embeddedUninstallerAvailable: uninstallerAvailable,
            hasInstalledArtifacts: hasArtifacts
        )
    }

    func installSystemComponents() async throws {
        guard let installer = embeddedInstallerURL,
              FileManager.default.isExecutableFile(atPath: installer.path) else {
            throw BackendClientError.processFailed("当前 App 不包含正式的系统组件 payload；源码开发请运行 macos/scripts/install-launchdaemon.sh。")
        }
        _ = try await Self.executePrivileged(Self.command([installer.path]))
    }

    func uninstallSystemComponents(removeUserData: Bool) async throws {
        guard let uninstaller = embeddedUninstallerURL,
              FileManager.default.isExecutableFile(atPath: uninstaller.path) else {
            throw BackendClientError.processFailed("当前 App 不包含受控系统组件卸载器。")
        }
        var arguments = [uninstaller.path]
        if removeUserData { arguments.append("--remove-user-data") }
        _ = try await Self.executePrivileged(Self.command(arguments))
    }

    func validate(document: String) async throws -> ValidationResult {
        try requireExecutable(validationHelperURL)
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(validationHelperURL, ["validate", "--config", url.path])
            guard let validation = try? JSONDecoder().decode(ValidationResult.self, from: result.stdout) else {
                throw result.error
            }
            return validation
        }
    }

    func loadConfiguration() async throws -> ConfigurationSnapshot {
        let url = URL(fileURLWithPath: Self.configurationPath)
        let output: Data
        do {
            output = try await Task.detached { try Data(contentsOf: url) }.value
        } catch {
            throw BackendClientError.processFailed(
                "无法读取系统配置。请重新运行 macos/scripts/install-launchdaemon.sh 一次以更新只读权限。"
            )
        }
        guard let document = String(data: output, encoding: .utf8) else {
            throw BackendClientError.invalidResponse
        }
        return ConfigurationSnapshot(document: document, revision: Self.configurationRevision(output))
    }

    func save(document: String, expectedRevision: String) async throws -> SaveOutcome {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(helper, [
                "control", "--operation", "save", "--input", url.path,
                "--expected-revision", expectedRevision,
            ])
            let response = try Self.decodeControlResponse(result)
            if let validation = response.validation, !validation.ok {
                throw BackendClientError.validationFailed(validation)
            }
            if response.errorCode == "REVISION_CONFLICT" {
                guard let revision = response.revision, !revision.isEmpty else {
                    throw BackendClientError.invalidResponse
                }
                throw BackendClientError.revisionConflict(currentRevision: revision)
            }
            guard response.ok, response.saved == true else {
                throw BackendClientError.processFailed(response.error ?? "Steer control service 拒绝保存配置。")
            }
            guard let revision = response.revision, !revision.isEmpty, let validation = response.validation else {
                throw BackendClientError.invalidResponse
            }
            return SaveOutcome(revision: revision, validation: validation)
        }
    }

    func apply(document: String, expectedRevision: String) async throws -> ApplyOutcome {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(helper, [
                "control", "--operation", "apply", "--input", url.path,
                "--expected-revision", expectedRevision,
            ])
            let response = try Self.decodeControlResponse(result)
            if let validation = response.validation, !validation.ok {
                throw BackendClientError.validationFailed(validation)
            }
            if response.errorCode == "REVISION_CONFLICT" {
                guard let revision = response.revision, !revision.isEmpty else {
                    throw BackendClientError.invalidResponse
                }
                throw BackendClientError.revisionConflict(currentRevision: revision)
            }
            if response.saved != true {
                throw BackendClientError.processFailed(response.error ?? "配置未保存。")
            }
            guard let revision = response.revision, !revision.isEmpty else {
                throw BackendClientError.invalidResponse
            }
            let status: RuntimeStatus
            if let responseStatus = response.status {
                status = responseStatus
            } else {
                status = try await self.status()
            }
            return ApplyOutcome(
                status: status, applied: response.applied == true,
                revision: revision, error: response.error ?? "",
                validation: response.validation,
                applyResult: response.applyResult
            )
        }
    }

    func setEnabled(_ enabled: Bool) async throws -> (ApplyOutcome, ConfigurationSnapshot) {
        let response = try await controlOperation(["set-enabled", "--enabled", enabled ? "true" : "false"])
        guard response.saved == true, let revision = response.revision,
              let payload = response.payload, let status = response.status else {
            throw BackendClientError.processFailed(response.error ?? "启用状态未保存")
        }
        let document = String(decoding: try JSONEncoder.pretty.encode(payload), as: UTF8.self)
        return (ApplyOutcome(status: status, applied: response.applied == true,
                             revision: revision, error: response.error ?? "", validation: response.validation,
                             applyResult: response.applyResult),
                ConfigurationSnapshot(document: document, revision: revision))
    }

    private func controlOperation(_ arguments: [String]) async throws -> ControlResponse {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let result = try await Self.execute(helper, ["control", "--operation"] + arguments)
        return try Self.decodeControlResponse(result)
    }

    func status() async throws -> RuntimeStatus {
        let response = try await controlOperation(["status"])
        guard response.ok, let status = response.status else {
            throw BackendClientError.processFailed(response.error ?? "状态获取失败")
        }
        return status
    }

    func overviewState() async throws -> OverviewLifecycleState {
        let response = try await controlOperation(["state"])
        guard response.ok, let payload = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "状态获取失败")
        }
        return try JSONDecoder().decode(OverviewLifecycleState.self, from: JSONEncoder().encode(payload))
    }

    func diff(document: String?) async throws -> IntentDiffPayload {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let response: ControlResponse
        if let document, !document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            response = try await withTemporaryDocument(document) { url in
                let result = try await Self.execute(helper, ["control", "--operation", "diff", "--input", url.path])
                return try Self.decodeControlResponse(result)
            }
        } else {
            response = try await controlOperation(["diff"])
        }
        guard response.ok, let payload = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "变更对比失败")
        }
        return try JSONDecoder().decode(IntentDiffPayload.self, from: JSONEncoder().encode(payload))
    }

    static func fetchTelemetry() async throws -> TelemetrySnapshot {
        let response = try await runTelemetryControl(["telemetry"])
        guard response.ok, let telemetry = response.telemetry else {
            throw BackendClientError.processFailed(response.error ?? "遥测数据获取失败")
        }
        return telemetry
    }

    static func closeTelemetryConnection(id: String?) async throws {
        var arguments = ["close-connection"]
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            arguments += ["--connection-id", id]
        }
        let response = try await runTelemetryControl(arguments)
        guard response.ok else {
            throw BackendClientError.processFailed(response.error ?? "断开连接失败")
        }
    }

    static func selectTelemetryProxy(group: String, target: String) async throws {
        let cleanGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGroup.isEmpty, !cleanTarget.isEmpty else {
            throw BackendClientError.processFailed("目标分组或节点不能为空")
        }
        let response = try await runTelemetryControl([
            "select-proxy", "--group", cleanGroup, "--target", cleanTarget,
        ])
        guard response.ok else {
            throw BackendClientError.processFailed(response.error ?? "切换出口节点失败")
        }
    }

    static func testTelemetryDelay(group: String?, target: String?) async throws -> [String: Int] {
        var arguments = ["delay-test"]
        if let group = group?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
            arguments += ["--group", group]
        } else if let target = target?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            arguments += ["--target", target]
        } else {
            throw BackendClientError.processFailed("测速目标不能为空")
        }
        let response = try await runTelemetryControl(arguments)
        guard response.ok, let payload = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "实时延迟测试失败")
        }
        struct DelayPayload: Decodable {
            let delays: [String: Int]?
        }
        let decoded = try JSONDecoder().decode(DelayPayload.self, from: JSONEncoder().encode(payload))
        return decoded.delays ?? [:]
    }

    private static func runTelemetryControl(_ arguments: [String]) async throws -> ControlResponse {
        let helper = URL(fileURLWithPath: installedHelperPath)
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw BackendClientError.helperUnavailable
        }
        let result = try await execute(helper, ["control", "--operation"] + arguments)
        return try decodeControlResponse(result)
    }

    func logs() async throws -> String {
        let sources = [
            ("control.error.log", "/Library/Logs/Steer/control.error.log"),
            ("control.log", "/Library/Logs/Steer/control.log"),
            ("sing-box.error.log", "/Library/Logs/Steer/sing-box.error.log"),
            ("sing-box.log", "/Library/Logs/Steer/sing-box.log"),
            ("subscription.error.log", "/Library/Logs/Steer/subscription.error.log"),
            ("subscription.log", "/Library/Logs/Steer/subscription.log"),
        ]
        let tailURL = URL(fileURLWithPath: "/usr/bin/tail")
        let collected = await withTaskGroup(of: (Int, String?).self) { group in
            for (index, (name, path)) in sources.enumerated() {
                group.addTask {
                    guard let result = try? await Self.execute(tailURL, ["-n", "120", path]),
                          result.status == 0 else {
                        return (index, nil)
                    }
                    let body = String(decoding: result.stdout, as: UTF8.self)
                        .replacingOccurrences(
                            of: "\u{001B}\\[[0-9;]*m",
                            with: "",
                            options: .regularExpression
                        )
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return (index, body.isEmpty ? nil : "== \(name) ==\n\(body)")
                }
            }
            var sections = Array<String?>(repeating: nil, count: sources.count)
            for await (index, section) in group {
                sections[index] = section
            }
            return sections.compactMap { $0 }
        }
        return collected.joined(separator: "\n\n")
    }

    func versions() async throws -> RuntimeVersions {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        let singBox = URL(fileURLWithPath: "/usr/local/libexec/steer/sing-box")
        try requireExecutable(helper)
        try requireExecutable(singBox)
        let helperResult = try await Self.execute(helper, ["version"])
        let singBoxResult = try await Self.execute(singBox, ["version", "--name"])
        let singBoxBuild = try await Self.execute(singBox, ["version"])
        let buildText = String(decoding: singBoxBuild.stdout, as: UTF8.self)
        let buildLines = buildText.split(separator: "\n")
        let tagsLine = buildLines.first {
            String($0).trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("tags:")
        }
        let tagsText = tagsLine.flatMap {
            $0.split(separator: ":", maxSplits: 1).last.map(String.init)
        } ?? ""
        let tags = tagsText.split { $0 == "," || $0.isWhitespace }.map(String.init)
        let manifest = try? JSONDecoder().decode(
            GeoManifestSummary.self,
            from: Data(contentsOf: URL(fileURLWithPath: Self.geoManifestPath))
        )
        return RuntimeVersions(
            helper: String(decoding: helperResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            singBox: String(decoding: singBoxResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            singBoxTags: tags,
            geoVersion: manifest?.upstream.version ?? "—",
            geoRuleCount: manifest?.rules.count
        )
    }

    func parseWireGuard(document: String) async throws -> WireGuardImportResult {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(helper, ["parse-wireguard", "--input", url.path])
            guard result.status == 0 else { throw result.error }
            return try JSONDecoder().decode(WireGuardImportResult.self, from: result.stdout)
        }
    }

    func parseNodes(document: String) async throws -> NodeImportResult {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(helper, ["parse-nodes", "--input", url.path])
            guard let parsed = try? JSONDecoder().decode(NodeImportResult.self, from: result.stdout) else {
                throw result.status == 0 ? BackendClientError.invalidResponse : result.error
            }
            return parsed
        }
    }

    func exportNode(node: JSONValue) async throws -> String {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let data = try JSONEncoder.pretty.encode(node)
        guard let document = String(data: data, encoding: .utf8) else {
            throw BackendClientError.invalidResponse
        }
        return try await withTemporaryDocument(document) { url in
            let result = try await Self.execute(helper, ["export-node", "--input", url.path])
            guard result.status == 0,
                  let exported = try? JSONDecoder().decode(NodeExportResult.self, from: result.stdout),
                  !exported.uri.isEmpty else {
                throw result.status == 0 ? BackendClientError.invalidResponse : result.error
            }
            return exported.uri
        }
    }

    func probe(kind: String, nodeID: String?, routeID: String?, download: Bool) async throws -> ProbeLatestResult {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        var arguments = ["probe", "--kind", kind]
        if let nodeID { arguments += ["--node", nodeID] }
        if let routeID { arguments += ["--route", routeID] }
        if download { arguments.append("--download") }
        let result = try await Self.execute(helper, arguments)
        guard let report = try? JSONDecoder().decode(ProbeLatestResult.self, from: result.stdout) else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return report
    }

    func diagnostics() async throws -> ProbeDiagnostics {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let result = try await Self.execute(helper, ["_diagnostics"])
        guard let diagnostics = try? JSONDecoder().decode(ProbeDiagnostics.self, from: result.stdout) else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return diagnostics
    }

    func probeResults() async throws -> ProbeLatestResults {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let result = try await Self.execute(helper, ["_probe-results"])
        guard let results = try? JSONDecoder().decode(ProbeLatestResults.self, from: result.stdout) else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return results
    }

    func subscriptionStatuses() async throws -> [SubscriptionRuntimeStatus] {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let result = try await Self.execute(helper, ["subscription", "status"])
        guard let response = try? JSONDecoder().decode(SubscriptionStatusResponse.self, from: result.stdout), response.ok else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return response.subscriptions
    }

    func updateSubscription(id: String) async throws {
        let response = try await controlOperation(["subscription-update", "--id", id])
        try Self.requireSubscriptionSuccess(response, fallback: "订阅更新失败。")
    }

    func cleanSubscription(id: String, nodeID: String) async throws {
        let response = try await controlOperation(["subscription-clean", "--id", id, "--node", nodeID])
        try Self.requireSubscriptionSuccess(response, fallback: "失效节点清理失败。")
    }

    func subscriptionNodes() async throws -> SubscriptionNodeInventory {
        let response = try await controlOperation(["subscription-nodes"])
        return try Self.decodeSubscriptionNodes(response, fallback: "订阅节点读取失败。")
    }

    func setSubscriptionNodeEnabled(
        subscriptionID: String, nodeID: String, enabled: Bool
    ) async throws -> SubscriptionNodeInventory {
        let response = try await controlOperation([
            "subscription-node-set", "--id", subscriptionID, "--node", nodeID,
            "--enabled", enabled ? "true" : "false",
        ])
        return try Self.decodeSubscriptionNodes(response, fallback: "订阅节点状态未更新。")
    }

    private static func requireSubscriptionSuccess(_ response: ControlResponse, fallback: String) throws {
        guard !response.ok else { return }
        if let code = response.errorCode, !code.isEmpty {
            throw BackendClientError.subscriptionOperationFailed(
                code: code, detail: response.error ?? fallback, validation: response.validation
            )
        }
        throw BackendClientError.processFailed(response.error ?? fallback)
    }

    private static func decodeSubscriptionNodes(
        _ response: ControlResponse, fallback: String
    ) throws -> SubscriptionNodeInventory {
        try requireSubscriptionSuccess(response, fallback: fallback)
        guard let payload = response.payload,
              let inventory = try? JSONDecoder().decode(
                  SubscriptionNodeInventory.self, from: JSONEncoder().encode(payload)
              ) else {
            throw BackendClientError.invalidResponse
        }
        return inventory
    }

    func geoCatalog(kind: String) async throws -> [String] {
        let helper = URL(fileURLWithPath: Self.installedHelperPath)
        try requireExecutable(helper)
        let result = try await Self.execute(helper, ["geo-catalog", "--kind", kind])
        guard let response = try? JSONDecoder().decode(GeoCatalogResponse.self, from: result.stdout) else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return response.names
    }

    private func requireExecutable(_ url: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw BackendClientError.helperUnavailable
        }
    }

    private var embeddedInstallerURL: URL? {
        Self.embeddedInstallerResource("install-embedded-payload.sh")
    }

    private var embeddedUninstallerURL: URL? {
        Self.embeddedInstallerResource("uninstall-embedded-payload.sh")
    }

    private static func fileFact(
        id: String,
        label: String,
        path: String,
        executable: Bool = false,
        readable: Bool = false
    ) -> SystemComponentFact {
        let url = URL(fileURLWithPath: path)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return SystemComponentFact(id: id, label: label, path: path, state: .missing, detail: "缺失")
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            return SystemComponentFact(id: id, label: label, path: path, state: .invalid, detail: "不是常规文件")
        }
        if executable && !FileManager.default.isExecutableFile(atPath: url.path) {
            return SystemComponentFact(id: id, label: label, path: path, state: .invalid, detail: "不可执行")
        }
        if readable && !FileManager.default.isReadableFile(atPath: url.path) {
            return SystemComponentFact(id: id, label: label, path: path, state: .invalid, detail: "当前管理员不可读")
        }
        return SystemComponentFact(id: id, label: label, path: path, state: .ready, detail: "就绪")
    }

    private static func replaceFact(
        in facts: inout [SystemComponentFact],
        id: String,
        state: SystemComponentFact.State,
        detail: String
    ) {
        guard let index = facts.firstIndex(where: { $0.id == id }) else { return }
        let current = facts[index]
        facts[index] = SystemComponentFact(
            id: current.id,
            label: current.label,
            path: current.path,
            state: state,
            detail: detail,
            requiredForInstallation: current.requiredForInstallation
        )
    }

    private static func markVersionMismatch(
        in facts: inout [SystemComponentFact],
        id: String,
        installed: URL,
        embedded: URL
    ) async {
        guard facts.first(where: { $0.id == id })?.ready == true else { return }
        guard let installedVersion = try? await execute(installed, ["version"]),
              let embeddedVersion = try? await execute(embedded, ["version"]),
              installedVersion.status == 0, embeddedVersion.status == 0 else {
            replaceFact(in: &facts, id: id, state: .invalid, detail: "无法读取版本")
            return
        }
        if installedVersion.stdout != embeddedVersion.stdout {
            replaceFact(in: &facts, id: id, state: .outdated, detail: "与 App payload 版本不一致")
        }
    }

    private static func markPayloadMismatch(
        in facts: inout [SystemComponentFact],
        id: String,
        installedPath: String,
        embedded: URL?
    ) {
        guard facts.first(where: { $0.id == id })?.ready == true, let embedded,
              let installedData = try? Data(contentsOf: URL(fileURLWithPath: installedPath)),
              let embeddedData = try? Data(contentsOf: embedded) else { return }
        if installedData != embeddedData {
            replaceFact(in: &facts, id: id, state: .outdated, detail: "与 App payload 不一致")
        }
    }

    private static func serviceFact(
        id: String,
        label: String,
        launchdLabel: String,
        requiredForInstallation: Bool = true,
        inactiveDetail: String = "未加载"
    ) async -> SystemComponentFact {
        let result = try? await execute(URL(fileURLWithPath: "/bin/launchctl"), ["print", "system/\(launchdLabel)"])
        return SystemComponentFact(
            id: id,
            label: label,
            path: "system/\(launchdLabel)",
            state: result?.status == 0 ? .ready : .inactive,
            detail: result?.status == 0 ? "已加载" : inactiveDetail,
            requiredForInstallation: requiredForInstallation
        )
    }

    private struct SavedConfigurationState: Decodable {
        struct Main: Decodable { let enabled: Bool? }
        let main: Main?
    }

    private static func savedConfigurationEnabled() -> Bool? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configurationPath)),
              let configuration = try? JSONDecoder().decode(SavedConfigurationState.self, from: data) else {
            return nil
        }
        return configuration.main?.enabled
    }

    private static func socketFact() -> SystemComponentFact {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: controlSocketPath) else {
            return SystemComponentFact(
                id: "control_socket", label: "本地控制 Socket", path: controlSocketPath, state: .missing, detail: "缺失"
            )
        }
        let ready = attributes[.type] as? FileAttributeType == .typeSocket
        return SystemComponentFact(
            id: "control_socket", label: "本地控制 Socket", path: controlSocketPath,
            state: ready ? .ready : .invalid, detail: ready ? "就绪" : "不是 Unix Socket"
        )
    }

    private static func embeddedInstallerResource(_ name: String) -> URL? {
        Bundle.main.resourceURL?
            .appendingPathComponent("Installer", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    private static func decodeControlResponse(_ result: ProcessResult) throws -> ControlResponse {
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: result.stdout) else {
            throw result.status == 0 ? BackendClientError.invalidResponse : result.error
        }
        return response
    }

    static func configurationRevision(_ content: Data) -> String {
        "sha256-" + SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    private func withTemporaryDocument<T>(
        _ document: String,
        operation: (URL) async throws -> T
    ) async throws -> T {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("steer-draft-\(UUID().uuidString).json")
        try Data(document.utf8).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await operation(url)
    }

    private struct ProcessResult: Sendable {
        let stdout: Data
        let stderr: String
        let status: Int32

        var error: BackendClientError {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .processFailed(message.isEmpty ? "steer-macos 执行失败（退出码 \(status)）。" : message)
        }
    }

    private static func execute(_ executable: URL, _ arguments: [String]) async throws -> ProcessResult {
        try await Task.detached {
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ProcessResult(
                stdout: output,
                stderr: String(decoding: errorOutput, as: UTF8.self),
                status: process.terminationStatus
            )
        }.value
    }

    private static func executePrivileged(_ shellCommand: String) async throws -> Data {
        let result = try await execute(URL(fileURLWithPath: "/usr/bin/osascript"), [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with administrator privileges",
            "-e", "end run",
            shellCommand,
        ])
        guard result.status == 0 else { throw result.error }
        return result.stdout
    }

    private static func command(_ arguments: [String]) -> String {
        arguments.map(shellQuote).joined(separator: " ")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Navigation state kept separate from AppModel so switching tabs or sub-tabs
/// only invalidates navigation-aware views without re-evaluating the entire app state.
@MainActor
final class AppNavigationState: ObservableObject {
    @Published var selectedPage: AppPage = .overview
    @Published var rulesSubTab: RulesSubTab = .flow
    @Published var flowFocus: RoutingGraph.Focus?
    @Published var diagnosticsSubTab: DiagnosticsSubTab = .connections
    @Published var dnsSubTab: DNSSubTab = .flow
    var dnsFlowSelection: String?
    var domainPrefill: DomainInput?
    private(set) var domainLaunchID: UUID?
    @Published var settingsSubTab: SettingsSubTab = .ip
    @Published var coreSubTab: CoreSubTab = .general

    func openDiagnostics(_ tab: DiagnosticsSubTab, input: DomainInput? = nil) {
        // The tab host retains previous views. Only an explicit new diagnostic
        // should replace the form, including a second request for the same host.
        domainPrefill = tab == .domain ? input : nil
        if domainPrefill != nil { domainLaunchID = UUID() }
        diagnosticsSubTab = tab
        selectedPage = .diagnostics
    }

    func selectSidebarPage(_ page: AppPage) {
        if page == .rules { rulesSubTab = .flow }
        if page == .dns && selectedPage != .dns { dnsSubTab = .flow }
        if page == .diagnostics && selectedPage != .diagnostics {
            openDiagnostics(.connections)
            return
        }
        selectedPage = page
    }
}

// Reserve slots synchronously on the main actor. Network operations suspend
// here and run in the background bridge or the packet tunnel extension.
@MainActor
final class ProbeQueue {
    static let connections = ProbeQueue(limit: 4)
    static let downloads = ProbeQueue(limit: 1)
    static func forTest(download: Bool) -> ProbeQueue { download ? downloads : connections }

    private let limit: Int
    private var running = 0
    private var pending: [@MainActor () async -> Void] = []
    init(limit: Int) { self.limit = limit }

    func enqueue(_ job: @escaping @MainActor () async -> Void) {
        pending.append(job)
        drain()
    }

    private func drain() {
        while running < limit && !pending.isEmpty {
            running += 1
            let job = pending.removeFirst()
            Task {
                await job()
                running -= 1
                drain()
            }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let navigation = AppNavigationState()

    var selectedPage: AppPage {
        get { navigation.selectedPage }
        set { navigation.selectedPage = newValue }
    }

    var rulesSubTab: RulesSubTab {
        get { navigation.rulesSubTab }
        set { navigation.rulesSubTab = newValue }
    }

    var settingsSubTab: SettingsSubTab {
        get { navigation.settingsSubTab }
        set { navigation.settingsSubTab = newValue }
    }
    @Published var rawJSON = "{\n  \"main\": {}\n}"
    @Published var runtime = RuntimeStatus()
    @Published private(set) var overviewLifecycle = OverviewLifecycleState()
    @Published var validation: ValidationResult?
    @Published private(set) var validationFocus: ValidationIssue?
    @Published var isDirty = false
    @Published var isBusy = false
    @Published var message = ""
    enum OperationErrorKind {
        case start
        case stop
        case apply
        case other
    }

    @Published var operationErrorTitle = ""
    @Published var operationErrorDetail = ""
    @Published private(set) var dismissedFailedApplySequence: String?
    private var operationErrorKind: OperationErrorKind = .other
    private var operationErrorApplySequence: String?

    func clearOperationError() {
        operationErrorTitle = ""
        operationErrorDetail = ""
        operationErrorKind = .other
        operationErrorApplySequence = nil
    }

    func dismissOperationError() {
        if let seq = runtime.lastApply?.sequence, runtime.lastApply?.result.ok == false {
            dismissedFailedApplySequence = seq
        }
        clearOperationError()
    }

    func recordOperationError(title: String, detail: String, kind: OperationErrorKind = .other) {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        operationErrorTitle = title
        operationErrorDetail = trimmed
        operationErrorKind = kind
        operationErrorApplySequence = runtime.lastApply?.sequence
        dismissedFailedApplySequence = nil
    }
    @Published var diagnosticsLog = ""
    @Published var versions = RuntimeVersions()
    @Published var systemComponentsInstalled = false
    @Published var embeddedInstallerAvailable = false
    @Published var embeddedUninstallerAvailable = false
    @Published var systemComponentsUpdateAvailable = false
    @Published var systemComponentsHaveArtifacts = false
    @Published var systemComponentFacts: [SystemComponentFact] = []
    @Published var subscriptionRuntime: [SubscriptionRuntimeStatus] = []
    /// Stored subscription nodes of the Saved configuration. They are shown
    /// next to the draft's manual nodes but never written into the draft.
    @Published private(set) var subscriptionNodeInventory = SubscriptionNodeInventory.empty {
        didSet {
            guard oldValue != subscriptionNodeInventory else { return }
            // Route details name their subscription nodes, so every derived
            // item list is rebuilt when the inventory actually changes.
            cachedSubscriptionNodeItems = nil
            cachedNodeItems = nil
            cachedRoutingGraph = nil
            cachedDraftItems.removeAll(keepingCapacity: true)
        }
    }
    @Published private(set) var subscriptionNodeError = ""
    @Published private(set) var latestProbeResults: [String: ProbeLatestResult] = [:]
    @Published private(set) var diagnosticsWarnings: [String] = []
    @Published private(set) var diagnosticsDNSCapture: DNSCaptureDiagnostic?
    @Published var geositeNames: [String] = []
    @Published var geoipNames: [String] = []
    // Mirrors the revision the editor started from, including saves that
    // complete while a newer local edit is already in progress.
    private(set) var savedDraftBaseline: String?
    @Published private(set) var savedRevision = ""
    @Published private(set) var revisionConflict: DraftRevisionConflict?
    @Published private(set) var pendingDraftAction: DraftGuardAction?
    @Published var pendingSubscriptionImport: IncomingSubscriptionImport?
    @Published private(set) var hasInitializedDraft = false
    @Published private(set) var activeProbeKeys: Set<String> = []
    @Published private var failedProbeRequests: Set<String> = []
    @Published private(set) var runningProbeKeys: Set<String> = []
    private var batchKeys: Set<String> = []
    var isBatchNodeProbeRunning: Bool { !batchKeys.isEmpty }
    @Published private(set) var stoppingBatchNodeProbes = false
    @Published private(set) var activeSubscriptionOperationIDs: Set<String> = []
    @Published private(set) var pendingDiff: IntentDiffPayload?
    @Published private(set) var isLoadingDiff = false
    @Published private(set) var pendingDiffError = ""
    private var diffRefreshTask: Task<Void, Never>?

    private let backend: BackendClient
    private var draftMutationSequence: UInt64 = 0
    // Offer a combined save only for one isolated subscription edit.
    @Published private(set) var subscriptionSyncTarget: String?
    var canStartSubscriptionEdit: Bool {
        canEditDraft && !isDirty && systemComponentsInstalled && !savedRevision.isEmpty && activeSubscriptionOperationIDs.isEmpty
    }
    func offerSubscriptionSync(_ id: String) {
        guard canSaveDraft, let item = draftItems(for: "subscriptions").first(where: { $0.identifier == id && $0.enabled }) else { return }
        let scope = subscriptionScope(item)
        if (scope.nodes || scope.rules) && downloadBlock(item) == nil { subscriptionSyncTarget = id }
    }
    private var cachedDraftDocument: String?
    private var cachedDraftValue: JSONValue?
    private var cachedDraftError: String?
    private var cachedRoutingGraph: RoutingGraph?
    var routingGraph: RoutingGraph {
        refreshDraftCache()
        if let cachedRoutingGraph { return cachedRoutingGraph }
        let graph = RoutingGraph(model: self)
        cachedRoutingGraph = graph
        return graph
    }

    private var cachedDraftItems: [String: [DraftItem]] = [:]
    private var cachedSubscriptionNodeItems: [DraftItem]?
    private var cachedNodeItems: [DraftItem]?
    private var subscriptionNodeInventorySequence: UInt64 = 0
    private(set) var draftDecodeCount = 0
    private var initialStateLoadInProgress = false
    private var isBackgroundStatusSyncInFlight = false
    private var didValidateInitialOverview = false
    private var queuedIncomingURL: URL?
    private var lastHandledIncomingURL: (value: String, time: Date)?
    private var terminationReply: ((Bool) -> Void)?

    private let exitStore: NextExitStore?
    @Published private(set) var nextExits: [NextExit] = []
    @Published private(set) var nextExitError: String?
    @Published private(set) var unreadableNextExits = false

    init(backend: BackendClient? = nil, exitStore: NextExitStore? = nil) {
        let client = backend ?? NEBackendClient()
        self.backend = client
        self.exitStore = exitStore ?? (client as? NEBackendClient).map {
            NextExitStore(paths: $0.paths, disconnected: { NEBackendClient.confirmedDisconnected })
        }
    }

    var canCancelPreselection: Bool {
        !isRunning && canEditDraft && activeSubscriptionOperationIDs.isEmpty && exitStore?.disconnected() == true
    }

    var canPreselect: Bool {
        canCancelPreselection && !isDirty && draftSyntaxError == nil && !unreadableNextExits
    }

    func refreshNextExits() {
        guard let exitStore else { return }
        do {
            let entries = try exitStore.read()
            if nextExits != entries { nextExits = entries }
            if unreadableNextExits { unreadableNextExits = false }
            if nextExitError != nil { nextExitError = nil }
        } catch {
            nextExits = []
            unreadableNextExits = true
            nextExitError = "无法读取出口预选，请清除后重新选择。"
        }
    }

    func preselect(_ request: NextExit) {
        guard canPreselect,
              let fresh = routingGraph.groups.first(where: { $0.pinKey == request.id }),
              fresh.nextExit(for: request.target) == request else { return }
        editNextExits { entries in
            if let index = entries.firstIndex(where: { $0.id == request.id }) {
                entries[index] = request
            } else {
                entries.append(request)
            }
        }
    }

    func cancelPreselection(_ request: NextExit) {
        guard canCancelPreselection else { return }
        editNextExits { $0.removeAll { $0 == request } }
    }

    func clearUnreadablePreselections() {
        guard canCancelPreselection, unreadableNextExits else { return }
        editNextExits(reset: true) { _ in }
    }

    private func editNextExits(reset: Bool = false, change: (inout [NextExit]) -> Void) {
        guard let exitStore else { return }
        do {
            nextExits = try exitStore.update(change, reset: reset)
            unreadableNextExits = false
            nextExitError = nil
        } catch POSIXError.EBUSY {
            nextExitError = "正在更新连接或配置，预选未更改，请稍后重试。"
        } catch {
            nextExitError = "未能保存出口预选，请刷新后重试。"
        }
    }

    var draftEnabled: Bool {
        parseDraft()?.objectValue?["main"]?.objectValue?["enabled"]?.boolValue ?? false
    }

    var canSaveDraft: Bool {
        !isBusy && pendingDraftAction == nil && isDirty
            && savedRevision.isEmpty == false && draftSyntaxError == nil
    }

    var systemComponentsNeedRepair: Bool {
        !systemComponentsInstalled && systemComponentsHaveArtifacts
    }

    var canSaveForPendingDraftAction: Bool {
        !isBusy && isDirty && draftSyntaxError == nil && pendingDraftAction != nil
            && (savedRevision.isEmpty == false
                || (pendingDraftAction == .installSystemComponents && !systemComponentsInstalled))
    }

    var canApplySaved: Bool {
        !isBusy && savedRevision.isEmpty == false && pendingDraftAction == nil
    }

    var canSaveAndApplyDraft: Bool {
        !isBusy && pendingDraftAction == nil && isDirty
            && savedRevision.isEmpty == false && draftSyntaxError == nil
    }

    var canEditDraft: Bool { !isBusy && pendingDraftAction == nil }

    var savedEnabled: Bool { overviewLifecycle.saved.available ? overviewLifecycle.saved.enabled : draftEnabled }

    // Saving main.enabled does not establish a VPN session. Both controls must
    // use the same live state, including after a failed apply or external stop.
    var isRunning: Bool { runtime.healthy }
    var canToggleEnabled: Bool { canApplySaved }

    var componentProblem: SystemComponentFact? {
        systemComponentFacts.first {
            ($0.state == .missing && $0.requiredForInstallation) || $0.state == .invalid
        }
    }

    var runtimeHasProblem: Bool { !runtime.error.isEmpty || componentProblem != nil }

    var runtimeStatusText: String {
        if runtimeHasProblem { return "服务状态异常" }
        return isRunning ? "服务运行正常" : "服务未运行"
    }

    var enableToggleHelp: String {
        if isBusy { return "保存或应用操作正在进行" }
        if pendingDraftAction != nil { return "请先完成当前工作副本确认" }
        if savedRevision.isEmpty { return "尚未加载已保存配置" }
        if isRunning { return "断开 Steer，保留未保存的修改" }
        return "使用已保存的配置连接 Steer，保留未保存的修改"
    }

    var hasActiveGeneration: Bool {
        runtime.healthy && !runtime.generationID.isEmpty && !runtime.intentDigest.isEmpty
    }

    var draftGuardTitle: String {
        pendingDraftAction?.title ?? "处理未保存修改"
    }

    var draftGuardExplanation: String {
        pendingDraftAction?.explanation ?? ""
    }

    var draftSyntaxError: String? {
        refreshDraftCache()
        return cachedDraftError
    }

    var draftSchemaVersion: Int {
        Int(parseDraft()?.objectValue?["main"]?.objectValue?["schema_version"]?.numberValue ?? 0)
    }

    var draftLogLevel: String {
        parseDraft()?.objectValue?["main"]?.objectValue?["log_level"]?.stringValue ?? "—"
    }

    var draftDNSCacheCapacityLabel: String {
        guard let value = parseDraft()?.objectValue?["main"]?.objectValue?["dns_cache_capacity"]?.numberValue,
              value != 0 else { return "默认" }
        return Int(value).formatted()
    }

    func itemCount(for key: String) -> Int {
        parseDraft()?.objectValue?[key]?.arrayValue?.count ?? 0
    }

    func draftValue(in section: String, key: String) -> JSONValue? {
        parseDraft()?.objectValue?[section]?.objectValue?[key]
    }

    func setDraftValue(in section: String, key: String, value: JSONValue?) {
        guard canEditDraft, var root = parseDraft()?.objectValue else { return }
        var object = root[section]?.objectValue ?? [:]
        if let value {
            object[key] = value
        } else {
            object.removeValue(forKey: key)
        }
        root[section] = .object(object)
        writeDraft(.object(root), context: "\(section).\(key)")
    }

    func enabledItemCount(for key: String) -> Int {
        draftItems(for: key).filter(\.enabled).count
    }

    func markDirty() {
        subscriptionSyncTarget = nil
        draftMutationSequence &+= 1
        isDirty = true
        validation = nil
        validationFocus = nil
        message = "工作副本有未保存修改"
    }

    func updateRawDraft(_ document: String) {
        guard canEditDraft, document != rawJSON else { return }
        rawJSON = document
        markDirty()
    }

    func refreshGeoCatalogs() async {
        if let names = try? await backend.geoCatalog(kind: "geosite") { geositeNames = names }
        if let names = try? await backend.geoCatalog(kind: "geoip") { geoipNames = names }
        if let current = try? await backend.versions() { versions = current }
    }

    func loadInitialState() {
        guard !hasInitializedDraft, !initialStateLoadInProgress,
              !isBusy, pendingDraftAction == nil else { return }
        initialStateLoadInProgress = true
        isBusy = true
        message = "正在连接 Steer 服务…"
        let documentBeforeLoad = rawJSON
        let sequenceBeforeLoad = draftMutationSequence
        let draftWasDirtyBeforeLoad = isDirty
        Task {
            defer {
                self.initialStateLoadInProgress = false
                self.isBusy = false
                if let queued = self.queuedIncomingURL {
                    self.queuedIncomingURL = nil
                    self.presentIncomingURL(queued)
                }
            }
            do {
                let components = await self.backend.componentStatus()
                self.updateComponentStatus(components)
                guard components.installed else {
                    self.hasInitializedDraft = true
                    self.message = self.componentProblem?.detail ?? "尚未安装系统组件，请查看「网络与设置 → 系统组件」。"
                    return
                }

                let snapshot = try await self.backend.loadConfiguration()
                let preservedConcurrentDraft = draftWasDirtyBeforeLoad || !self.draftMatches(
                    document: documentBeforeLoad, sequence: sequenceBeforeLoad
                )
                if preservedConcurrentDraft {
                    self.savedDraftBaseline = snapshot.document
                    self.savedRevision = snapshot.revision
                    self.revisionConflict = nil
                    self.isDirty = true
                } else {
                    self.replaceDraft(with: snapshot)
                }
                self.hasInitializedDraft = true
                Task {
                    await OnDemandStore.shared.restoreAfterAppQuitIfNeeded()
                    await OnDemandStore.shared.refreshSystemStatus()
                    await OnDemandStore.shared.syncSnapshotNow()
                }
                let lifecycle = try await self.backend.overviewState()
                self.installOverviewLifecycle(lifecycle)
                await self.refreshSubscriptionNodesIfAvailable()
                if !preservedConcurrentDraft {
                    self.validation = lifecycle.saved.validation
                    self.didValidateInitialOverview = true
                } else {
                    let document = self.rawJSON
                    let sequence = self.draftMutationSequence
                    if let validation = try? await self.backend.validate(document: document),
                       self.draftMatches(document: document, sequence: sequence) {
                        self.validation = validation
                    }
                }
                if let diagnostics = try? await self.backend.diagnostics() {
                    self.installDiagnostics(diagnostics)
                }
                if let probeResults = try? await self.backend.probeResults() {
                    self.installProbeResults(probeResults)
                }
                async let versionsTask = self.backend.versions()
                async let subscriptionRuntimeTask = self.backend.subscriptionStatuses()
                async let geositeTask = self.backend.geoCatalog(kind: "geosite")
                async let geoipTask = self.backend.geoCatalog(kind: "geoip")
                self.versions = try await versionsTask
                self.subscriptionRuntime = try await subscriptionRuntimeTask
                self.geositeNames = try await geositeTask
                self.geoipNames = try await geoipTask
                if preservedConcurrentDraft {
                    self.message = "已连接服务；载入期间产生的本地修改已保留，尚未保存"
                } else {
                    self.message = self.runtimeStatusText
                }
            } catch {
                self.runtime.error = "状态获取失败：\(error.localizedDescription)"
                self.message = "连接 Steer 服务失败：\(error.localizedDescription)"
            }
        }
    }

    func installSystemComponents() {
        requestGuardedDraftAction(.installSystemComponents)
    }

    func uninstallSystemComponents(removeUserData: Bool) {
        guard !isBusy else { return }
        perform(message: removeUserData
                ? "正在卸载 Steer 系统组件并删除用户数据；macOS 将请求管理员授权…"
                : "正在卸载 Steer 系统组件；macOS 将请求管理员授权…",
                errorTitle: "卸载系统组件失败") {
            try await self.backend.uninstallSystemComponents(removeUserData: removeUserData)
            let components = await self.backend.componentStatus()
            self.updateComponentStatus(components)
            guard !components.installed && !components.hasInstalledArtifacts else {
                throw BackendClientError.processFailed("卸载器已结束，但仍检测到 Steer 程序组件。")
            }
            self.runtime = RuntimeStatus()
            self.overviewLifecycle = OverviewLifecycleState()
            self.versions = RuntimeVersions()
            self.subscriptionRuntime = []
            self.subscriptionNodeInventory = .empty
            self.geositeNames = []
            self.geoipNames = []
            if removeUserData {
                self.savedDraftBaseline = nil
                self.savedRevision = ""
                self.isDirty = true
                self.message = "系统组件和用户数据已删除；当前工作副本未保存"
            } else {
                self.message = "系统组件已卸载；已保留 /Library/Application Support/Steer/config、state 与 /Library/Logs/Steer"
            }
        }
    }

    func refreshStatus() {
        NEBackendClient.invalidateCachedTunnelManager()
        perform(message: "正在读取运行状态…") {
            async let lifecycle = self.backend.overviewState()
            let components = await self.backend.componentStatus()
            self.updateComponentStatus(components)
            do {
                self.installOverviewLifecycle(try await lifecycle)
            } catch {
                self.runtime.error = "状态获取失败：\(error.localizedDescription)"
                throw error
            }
            if components.installed { await self.refreshSubscriptionNodesIfAvailable() }
            self.message = self.runtimeStatusText
        }
    }

    private var needsFollowUpExternalSync = false

    func handleExternalVPNStatusChange() {
        guard hasInitializedDraft, !initialStateLoadInProgress else { return }
        guard !isBusy, !isBackgroundStatusSyncInFlight, pendingDraftAction == nil else {
            needsFollowUpExternalSync = true
            return
        }
        needsFollowUpExternalSync = false
        isBackgroundStatusSyncInFlight = true
        Task {
            defer {
                self.isBackgroundStatusSyncInFlight = false
                if self.needsFollowUpExternalSync {
                    self.needsFollowUpExternalSync = false
                    self.handleExternalVPNStatusChange()
                }
            }
            async let lifecycleTask = self.backend.overviewState()
            let components = await self.backend.componentStatus()
            await OnDemandStore.shared.refreshSystemStatus()
            await OnDemandStore.shared.syncSnapshotNow()
            self.updateComponentStatus(components)
            if let lifecycle = try? await lifecycleTask {
                self.installOverviewLifecycle(lifecycle)
            }
        }
    }

    func refreshLogs() {
        perform(message: "正在读取最近日志…") {
            self.diagnosticsLog = try await self.backend.logs()
            self.message = self.diagnosticsLog.isEmpty ? "当前没有日志输出" : "已读取最近日志"
        }
    }

    func clearLogs() {
        perform(message: "正在清空日志…") {
            try await self.backend.clearLogs()
            self.diagnosticsLog = ""
            self.message = "已清空日志"
        }
    }

    func refreshDiagnostics() {
        perform(message: "正在刷新诊断数据…") {
            async let lifecycle = self.backend.overviewState()
            async let diagnostics = self.backend.diagnostics()
            async let probeResults = self.backend.probeResults()
            async let logs = self.backend.logs()
            self.installOverviewLifecycle(try await lifecycle)
            self.installDiagnostics(try await diagnostics)
            self.installProbeResults(try await probeResults)
            self.diagnosticsLog = try await logs
            self.message = "诊断数据已刷新"
        }
    }

    func previewNodeImport(_ document: String) async -> NodeImportPreview? {
        guard !isBusy, pendingDraftAction == nil else { return nil }
        isBusy = true
        message = "正在解析节点分享链接…"
        defer { isBusy = false }
        do {
            let result = try await backend.parseNodes(document: document)
            let preview = NodeImportPreview(
                items: result.nodes.compactMap(NodeImportPreviewItem.init(value:)),
                skipped: result.skipped,
                skippedReasons: result.skippedReasons
            )
            message = result.skipped == 0
                ? "已解析 \(preview.items.count) 个节点；确认前不会修改工作副本"
                : "已解析 \(preview.items.count) 个节点；\(preview.skippedSummary ?? "")"
            return preview
        } catch {
            message = "导入节点失败：\(error.localizedDescription)"
            return nil
        }
    }

    func exportNode(_ item: DraftItem) async -> String? {
        guard !isBusy, pendingDraftAction == nil,
              let object = nodeObject(for: item) else { return nil }
        isBusy = true
        message = "正在导出节点分享链接…"
        defer { isBusy = false }
        do {
            let link = try await backend.exportNode(node: .object(object))
            message = "已生成 \(item.title) 的分享链接"
            return link
        } catch {
            message = "导出节点失败：\(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func confirmNodeImport(_ preview: NodeImportPreview) -> Bool {
        guard !isBusy, pendingDraftAction == nil else { return false }
        let selected = preview.items.filter(\.selected)
        guard !selected.isEmpty else {
            message = "请至少选择一个节点"
            return false
        }
        var imported = false
        mutateCollection("nodes") { values in
            values.append(contentsOf: selected.map { .object($0.importedObject()) })
            imported = true
        }
        guard imported else { return false }
        message = preview.skipped == 0
            ? "已导入 \(selected.count) 个节点到工作副本"
            : "已导入 \(selected.count) 个节点；\(preview.skippedSummary ?? "")"
        return true
    }

    func validateCleanInitialDraftIfNeeded() {
        guard !didValidateInitialOverview,
              hasInitializedDraft,
              !isDirty,
              validation == nil,
              draftSyntaxError == nil,
              !isBusy,
              pendingDraftAction == nil else { return }
        didValidateInitialOverview = true
        let document = rawJSON
        let sequence = draftMutationSequence
        Task {
            guard let result = try? await backend.validate(document: document),
                  draftMatches(document: document, sequence: sequence) else { return }
            validation = result
        }
    }

    func validate() {
        let document = rawJSON
        let sequence = draftMutationSequence
        perform(message: "正在校验…") {
            let result = try await self.backend.validate(document: document)
            guard self.draftMatches(document: document, sequence: sequence) else {
                self.message = "校验完成，但工作副本已变化；旧结果已丢弃"
                return
            }
            self.validation = result
            self.message = result.ok ? "校验通过" : "校验发现问题"
        }
    }

    func focusValidationIssue(_ issue: ValidationIssue) {
        if let tab = issue.dnsTab {
            navigation.dnsSubTab = tab
            selectedPage = .dns
            validationFocus = issue
            return
        }
        switch issue.objectType {
        case "steer":
            selectedPage = .core
            navigation.coreSubTab = .general
        case "node":
            selectedPage = .rules
            rulesSubTab = .nodes
        case "wireguard_tunnel":
            selectedPage = .rules
            rulesSubTab = .wireguard
        case "route":
            selectedPage = .rules
            rulesSubTab = .routes
        case "local_proxy":
            selectedPage = .core
            navigation.coreSubTab = .proxies
        case "rule":
            selectedPage = .rules
            rulesSubTab = .rules
        case "rule_set":
            selectedPage = .rules
            rulesSubTab = .ruleSets
        case "subscription":
            selectedPage = .subscriptions
        default:
            return
        }
        validationFocus = issue
    }

    func navigateToDestination(_ destination: String?) {
        switch destination {
        case "flow":
            selectedPage = .rules; rulesSubTab = .flow
        case "nodes":
            selectedPage = .rules; rulesSubTab = .nodes
        case "routes":
            selectedPage = .rules; rulesSubTab = .routes
        case "subscriptions":
            selectedPage = .subscriptions
        case "wireguard":
            selectedPage = .rules; rulesSubTab = .wireguard
        case "rules":
            selectedPage = .rules; rulesSubTab = .rules
        case "rule_sets":
            selectedPage = .rules; rulesSubTab = .ruleSets
        case "dns":
            navigation.dnsSubTab = .flow
            selectedPage = .dns
        case "dns_profiles":
            navigation.dnsSubTab = .profiles
            selectedPage = .dns
        case "bootstrap", "dns_cache":
            navigation.dnsSubTab = .bootstrap
            selectedPage = .dns
        case "dns_hosts":
            navigation.dnsSubTab = .hosts
            selectedPage = .dns
        case "proxies":
            selectedPage = .core; navigation.coreSubTab = .proxies
        case "general":
            selectedPage = .core; navigation.coreSubTab = .general
        case "connections":
            navigation.openDiagnostics(.connections)
        case "diagnostics":
            navigation.openDiagnostics(.network)
        case "configuration":
            selectedPage = .core
            navigation.coreSubTab = .raw
        case "auto_connect", "ondemand":
            selectedPage = .settings; settingsSubTab = .autoConnect
        case "system":
            selectedPage = .settings; settingsSubTab = .system
        default:
            break
        }
    }

    private enum RouteCompilerTag {
        case primary(routeID: String)
        case auto(routeID: String)
        case smart(routeID: String, policyID: String)
        case udp(routeID: String)
        case udpAuto(routeID: String)
        case udpSmart(routeID: String, policyID: String)
        case member(routeID: String, nodeID: String, isUDP: Bool)
    }

    private func parseRouteCompilerTag(_ rest: String, knownRouteIDs: [String]) -> RouteCompilerTag {
        let sortedKnownIDs = knownRouteIDs.sorted { $0.count > $1.count }
        for routeID in sortedKnownIDs {
            if rest == routeID { return .primary(routeID: routeID) }
            if rest == "\(routeID)-udp-smart" { return .udpSmart(routeID: routeID, policyID: "") }
            if rest.hasPrefix("\(routeID)-udp-smart-") {
                return .udpSmart(routeID: routeID, policyID: String(rest.dropFirst("\(routeID)-udp-smart-".count)))
            }
            if rest == "\(routeID)-udp-auto" { return .udpAuto(routeID: routeID) }
            if rest == "\(routeID)-smart" { return .smart(routeID: routeID, policyID: "") }
            if rest.hasPrefix("\(routeID)-smart-") {
                return .smart(routeID: routeID, policyID: String(rest.dropFirst("\(routeID)-smart-".count)))
            }
            if rest == "\(routeID)-auto" { return .auto(routeID: routeID) }
            if rest == "\(routeID)-udp" { return .udp(routeID: routeID) }
            if rest.hasPrefix("\(routeID)-udp-node-") {
                let nodeID = String(rest.dropFirst("\(routeID)-udp-node-".count))
                return .member(routeID: routeID, nodeID: nodeID, isUDP: true)
            }
            if rest.hasPrefix("\(routeID)-node-") {
                let nodeID = String(rest.dropFirst("\(routeID)-node-".count))
                return .member(routeID: routeID, nodeID: nodeID, isUDP: false)
            }
        }
        if rest.hasSuffix("-udp-smart") {
            return .udpSmart(routeID: String(rest.dropLast("-udp-smart".count)), policyID: "")
        }
        if let range = rest.range(of: "-udp-smart-") {
            return .udpSmart(routeID: String(rest[..<range.lowerBound]), policyID: String(rest[range.upperBound...]))
        }
        if rest.hasSuffix("-udp-auto") {
            return .udpAuto(routeID: String(rest.dropLast("-udp-auto".count)))
        }
        if rest.hasSuffix("-smart") {
            return .smart(routeID: String(rest.dropLast("-smart".count)), policyID: "")
        }
        if let range = rest.range(of: "-smart-") {
            return .smart(routeID: String(rest[..<range.lowerBound]), policyID: String(rest[range.upperBound...]))
        }
        if rest.hasSuffix("-auto") {
            return .auto(routeID: String(rest.dropLast("-auto".count)))
        }
        if let udpNodeRange = rest.range(of: "-udp-node-") {
            return .member(
                routeID: String(rest[..<udpNodeRange.lowerBound]),
                nodeID: String(rest[udpNodeRange.upperBound...]),
                isUDP: true
            )
        }
        if let nodeRange = rest.range(of: "-node-") {
            return .member(
                routeID: String(rest[..<nodeRange.lowerBound]),
                nodeID: String(rest[nodeRange.upperBound...]),
                isUDP: false
            )
        }
        if rest.hasSuffix("-udp") {
            return .udp(routeID: String(rest.dropLast("-udp".count)))
        }
        return .primary(routeID: rest)
    }

    private func lookupNodeNameInDraftOrSubscription(id: String, root: [String: JSONValue]?) -> String? {
        if let items = root?["nodes"]?.arrayValue {
            for item in items {
                guard let obj = item.objectValue, obj["id"]?.stringValue == id else { continue }
                if let name = obj["name"]?.stringValue, !name.isEmpty { return name }
                let kind = obj["type"]?.stringValue ?? ""
                return draftItemFallbackTitle(key: "nodes", kind: kind)
            }
        }
        for sub in subscriptionNodeInventory.subscriptions {
            for node in sub.nodes where node.id == id {
                if let name = node.object["name"]?.stringValue, !name.isEmpty { return name }
                return "未命名节点"
            }
        }
        return nil
    }

    func nodeDisplayTitle(forID identifier: String) -> String {
        referencedTitle(key: "nodes", identifier: identifier)
    }

    func displayMemberName(forSelectorMemberTag raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.hasPrefix("steer-route-") else {
            return displayName(forCompilerTag: trimmed)
        }
        let root = parseDraft()?.objectValue
        let knownRouteIDs = (root?["routes"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
        let rest = String(trimmed.dropFirst("steer-route-".count))
        switch parseRouteCompilerTag(rest, knownRouteIDs: knownRouteIDs) {
        case .auto, .udpAuto:
            return "自动选优"
        case let .smart(routeID, policyID):
            return selectorAuto(for: routeID, udp: false, policyID: policyID)?.strategyLabel ?? "智能切换"
        case let .udpSmart(routeID, policyID):
            return selectorAuto(for: routeID, udp: true, policyID: policyID)?.strategyLabel ?? "智能切换"
        case let .member(_, nodeID, _):
            return lookupNodeNameInDraftOrSubscription(id: nodeID, root: root) ?? "未命名节点"
        case .primary, .udp:
            return displayName(forCompilerTag: trimmed)
        }
    }

    func displayName(forCompilerTag raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "direct" { return "直连" }
        if trimmed == "reject" || trimmed == "block" { return "拒绝" }
        if trimmed == "steer-dns" { return "系统 DNS" }
        if trimmed == "steer-tun" { return "TUN 虚拟网卡" }
        if trimmed == "steer-geodata" { return "Geo 规则数据" }
        if trimmed == "steer-dns-bootstrap" { return "Bootstrap DNS" }

        let root = parseDraft()?.objectValue
        func objectTitle(_ object: [String: JSONValue], collection: String) -> String {
            if let name = object["name"]?.stringValue, !name.isEmpty { return name }
            let kind = draftItemKind(for: collection, object: object)
            if collection == "routes" {
                if kind == "direct" { return "直连" }
                if kind == "block" { return "拒绝" }
            }
            return draftItemFallbackTitle(key: collection, kind: kind)
        }
        func lookupName(collection: String, id: String) -> String? {
            guard let items = root?[collection]?.arrayValue else { return nil }
            for item in items {
                guard let obj = item.objectValue, obj["id"]?.stringValue == id else { continue }
                return objectTitle(obj, collection: collection)
            }
            return nil
        }
        func lookupNodeName(id: String) -> String? {
            lookupNodeNameInDraftOrSubscription(id: id, root: root)
        }
        func lookupRouteName(id: String) -> String {
            if let found = lookupName(collection: "routes", id: id) { return found }
            if id == "direct" { return "直连" }
            if id == "block" || id == "reject" { return "拒绝" }
            return "未命名路由"
        }

        if trimmed.hasPrefix("steer-route-") {
            let knownRouteIDs = (root?["routes"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
            let rest = String(trimmed.dropFirst("steer-route-".count))
            switch parseRouteCompilerTag(rest, knownRouteIDs: knownRouteIDs) {
            case .auto:
                return "自动选优"
            case .udpAuto:
                return "自动选优 (UDP)"
            case let .smart(routeID, policyID):
                return selectorAuto(for: routeID, udp: false, policyID: policyID)?.strategyLabel ?? "智能切换"
            case let .udpSmart(routeID, policyID):
                let base = selectorAuto(for: routeID, udp: true, policyID: policyID)?.strategyLabel ?? "智能切换"
                return "\(base) (UDP)"
            case let .member(routeID, nodeID, isUDP):
                let rName = lookupRouteName(id: routeID)
                let nName = lookupNodeName(id: nodeID) ?? "未命名节点"
                return isUDP ? "\(rName) / \(nName) (UDP)" : "\(rName) / \(nName)"
            case let .udp(routeID):
                return "\(lookupRouteName(id: routeID)) (UDP)"
            case let .primary(routeID):
                return lookupRouteName(id: routeID)
            }
        }
        if trimmed.hasPrefix("steer-node-") {
            let id = String(trimmed.dropFirst("steer-node-".count))
            return lookupNodeName(id: id) ?? "未命名节点"
        }
        if trimmed.hasPrefix("steer-wg-") {
            let id = String(trimmed.dropFirst("steer-wg-".count))
            return lookupName(collection: "wireguard_tunnels", id: id) ?? "未命名隧道"
        }
        if trimmed.hasPrefix("steer-local-") {
            let id = String(trimmed.dropFirst("steer-local-".count))
            return lookupName(collection: "local_proxies", id: id) ?? "未命名本地代理"
        }
        if trimmed.hasPrefix("steer-dns-") {
            let rest = String(trimmed.dropFirst("steer-dns-".count))
            if let viaRange = rest.range(of: "-via-") {
                let profileID = String(rest[..<viaRange.lowerBound])
                let rawRoute = String(rest[viaRange.upperBound...])
                let businessRoute = rawRoute.components(separatedBy: "-pool-").first ?? rawRoute
                let key = DNSPathKey(profile: profileID, route: businessRoute)
                let local = dnsLocalGroups.first { $0.key == key }
                let routeID = local.map { $0.exit.isEmpty ? businessRoute : $0.exit } ?? dnsDefaultOutlet(profileID)
                let pName = lookupName(collection: "dns_profiles", id: profileID) ?? "DNS"
                let rName = lookupRouteName(id: routeID)
                return "\(pName)（查询经 \(rName)）"
            }
            return lookupName(collection: "dns_profiles", id: rest) ?? "DNS"
        }
        if trimmed.hasPrefix("steer-geosite-") {
            return "geosite:" + trimmed.dropFirst("steer-geosite-".count)
        }
        if trimmed.hasPrefix("steer-geoip-") {
            return "geoip:" + trimmed.dropFirst("steer-geoip-".count)
        }
        if trimmed.hasPrefix("steer-ruleset-") {
            let id = String(trimmed.dropFirst("steer-ruleset-".count))
            return lookupName(collection: "rule_sets", id: id) ?? "未命名规则集"
        }
        if let found = lookupName(collection: "routes", id: trimmed)
            ?? lookupNodeName(id: trimmed)
            ?? lookupName(collection: "wireguard_tunnels", id: trimmed)
            ?? lookupName(collection: "local_proxies", id: trimmed)
            ?? lookupName(collection: "dns_profiles", id: trimmed)
            ?? lookupName(collection: "rule_sets", id: trimmed)
            ?? lookupName(collection: "rules", id: trimmed) {
            return found
        }
        if trimmed.range(of: #"^cfg(?:[0-9a-f]{4,}|[-_][A-Za-z0-9_-]+)$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return "未命名出口"
        }
        for (prefix, fallback) in [
            ("node-", "未命名节点"),
            ("route-", "未命名路由"),
            ("wg-", "未命名隧道"),
            ("proxy-", "未命名本地代理"),
            ("dns-", "DNS"),
            ("ruleset-", "远程规则集"),
            ("rule-", "自定义规则"),
            ("subscription-", "来源"),
        ] where trimmed.hasPrefix(prefix) {
            return fallback
        }
        return trimmed
    }

    func formatRuleDisplay(rule: String, payload: String) -> String {
        let combined = [rule, payload]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !combined.isEmpty else { return "—" }
        let lowered = combined.lowercased()
        if lowered == "final" || lowered == "default" { return "默认规则" }

        // Strip trailing " => route(...)" since the outbound chain column already displays it cleanly
        var text = combined
        if let arrowRange = text.range(of: " => route(") {
            text = String(text[..<arrowRange.lowerBound])
        }
        text = text
            .replacingOccurrences(of: "rule_set=", with: "")
            .replacingOccurrences(of: "steer-geosite-", with: "geosite:")
            .replacingOccurrences(of: "steer-geoip-", with: "geoip:")

        // Replace embedded compiler tags (steer-route-*, steer-node-*, steer-wg-*, steer-local-*, steer-dns-*, steer-ruleset-*, etc.) and raw cfg* IDs
        let pattern = #"steer-(?:route|node|wg|local|dns|ruleset|tun|geodata)-[A-Za-z0-9_-]+|\bsteer-(?:dns|tun)\b|\bcfg(?:[0-9a-fA-F]{4,}|[-_][A-Za-z0-9_-]+)\b"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            var result = text
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                let token = String(result[range])
                result.replaceSubrange(range, with: displayName(forCompilerTag: token))
            }
            text = result
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func takeValidationFocus(objectType: String) -> ValidationIssue? {
        guard validationFocus?.objectType == objectType else { return nil }
        let issue = validationFocus
        validationFocus = nil
        return issue
    }

    func saveAndApplyDraft() {
        guard !isBusy, pendingDraftAction == nil, savedRevision.isEmpty == false else { return }
        let document = rawJSON
        let expectedRevision = savedRevision
        let draftSequence = draftMutationSequence
        perform(message: "正在保存并应用配置…", errorTitle: "保存并应用失败", errorKind: .apply) {
            do {
                try await self.applyCurrentDraft(
                    document: document,
                    expectedRevision: expectedRevision,
                    draftSequence: draftSequence
                )
            } catch {
                if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                if self.recordRevisionConflict(error, operation: .apply) { return }
                throw error
            }
        }
    }

    func applySaved() {
        guard !isBusy, pendingDraftAction == nil else { return }
        let draftWasDirty = isDirty
        let draftDocumentBeforeApply = rawJSON
        let draftSequenceBeforeApply = draftMutationSequence
        perform(message: "正在应用已保存配置…", errorTitle: "应用配置失败", errorKind: .apply) {
            let snapshot = try await self.backend.loadConfiguration()
            let outcome: ApplyOutcome
            do {
                outcome = try await self.backend.apply(
                    document: snapshot.document,
                    expectedRevision: snapshot.revision
                )
            } catch let error as BackendClientError {
                if case .revisionConflict = error {
                    self.message = "服务器配置在应用前再次变化；运行配置未改变，请重试"
                    return
                }
                if case let .validationFailed(result) = error {
                    if !draftWasDirty,
                       self.draftMatches(document: snapshot.document, sequence: draftSequenceBeforeApply) {
                        self.validation = result
                    }
                    self.message = "已保存配置校验失败：\(result.errors.count) 个错误，运行配置未改变"
                    return
                }
                throw error
            }

            self.runtime = outcome.status
            await self.refreshOverviewLifecycleIfAvailable()
            await self.refreshProbeResultsIfAvailable()
            self.updateComponentStatus(await self.backend.componentStatus())
            if !draftWasDirty,
               self.draftMatches(
                   document: draftDocumentBeforeApply,
                   sequence: draftSequenceBeforeApply
               ) {
                self.replaceDraft(with: ConfigurationSnapshot(
                    document: outcome.updatedDocument ?? snapshot.document,
                    revision: outcome.revision
                ))
                self.validation = outcome.validation
            }
            if outcome.applied {
                self.clearOperationError()
                self.message = self.runtime.healthy
                    ? "已保存配置已应用，Steer 运行正常"
                    : "已保存配置已应用，Steer 已停用"
                self.appendUnchangedRuntimeNotice(outcome)
            } else {
                let reason = outcome.error.isEmpty ? "运行配置未改变，请查看「连接与诊断 → 网络与日志」。" : outcome.error
                self.recordOperationError(title: "应用配置失败", detail: reason, kind: .apply)
                self.message = "已保存配置应用失败：\(outcome.error.isEmpty ? "运行配置未改变" : outcome.error)"
            }
        }
    }

    func setEnabledAndApply(_ enabled: Bool) {
        guard canToggleEnabled else { return }
        clearOperationError()
        let document = rawJSON
        let sequence = draftMutationSequence
        let wasDirty = isDirty
        perform(
            message: enabled ? "正在启用 Steer…" : "正在停用 Steer…",
            errorTitle: enabled ? "启动 Steer 失败" : "停用 Steer 失败",
            errorKind: enabled ? .start : .stop
        ) {
            let (outcome, snapshot) = try await self.backend.setEnabled(enabled)
            self.runtime = outcome.status
            self.overviewLifecycle.saved.available = true
            self.overviewLifecycle.saved.enabled = enabled
            if !wasDirty, self.draftMatches(document: document, sequence: sequence) {
                self.replaceDraft(with: snapshot)
            }
            // Dirty drafts keep their original revision so a later save cannot
            // overwrite subscription changes that were not present in the draft.
            await self.refreshOverviewLifecycleIfAvailable()
            await self.refreshProbeResultsIfAvailable()
            if outcome.applied {
                self.clearOperationError()
            } else {
                let reason = outcome.error.isEmpty ? "未能完成操作，请查看「连接与诊断 → 网络与日志」。" : outcome.error
                self.recordOperationError(
                    title: enabled ? "启动 Steer 失败" : "停用 Steer 失败",
                    detail: reason,
                    kind: enabled ? .start : .stop
                )
            }
            self.message = outcome.applied
                ? (enabled ? "Steer 已启用" : "Steer 已停用并清理运行资源")
                : "启用状态已保存，但应用失败：\(outcome.error)"
            if outcome.applied { self.appendUnchangedRuntimeNotice(outcome) }
            if self.isDirty { self.message += "；未保存修改已保留" }
        }
    }

    func saveDraft() {
        guard !isBusy, pendingDraftAction == nil, isDirty, savedRevision.isEmpty == false else { return }
        let document = rawJSON
        let expectedRevision = savedRevision
        let draftSequence = draftMutationSequence
        perform(message: "正在保存配置…") {
            do {
                try await self.saveCurrentDraft(
                    document: document,
                    expectedRevision: expectedRevision,
                    draftSequence: draftSequence
                )
            } catch {
                if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                if self.recordRevisionConflict(error, operation: .save) { return }
                throw error
            }
        }
    }

    func loadDraft() {
        requestGuardedDraftAction(.reload)
    }

    func discardDraftChanges() {
        guard !isBusy, pendingDraftAction == nil, isDirty else { return }
        reloadDraftNow(discardedLocalChanges: true)
    }

    func beginTerminationGuard(reply: @escaping (Bool) -> Void) -> Bool {
        guard isDirty else { return false }
        guard !isBusy, pendingDraftAction == nil else {
            message = "当前操作尚未完成，已取消退出"
            return false
        }
        pendingDraftAction = .terminate
        terminationReply = reply
        return true
    }

    func resolveDraftGuard(_ decision: DraftGuardDecision) {
        guard let action = pendingDraftAction else { return }
        pendingDraftAction = nil

        switch decision {
        case .cancel:
            message = "已取消，配置未发生变化"
            finishTerminationIfNeeded(action: action, allow: false)
        case .discard:
            switch action {
            case .reload:
                reloadDraftNow(discardedLocalChanges: true)
            case .installSystemComponents:
                installSystemComponentsNow(decision: .discard)
            case .terminate:
                finishTerminationIfNeeded(action: action, allow: true)
            }
        case .save:
            switch action {
            case .reload:
                saveThenReloadDraft()
            case .installSystemComponents:
                installSystemComponentsNow(decision: .save)
            case .terminate:
                saveBeforeTermination()
            }
        }
    }

    private func requestGuardedDraftAction(_ action: DraftGuardAction) {
        guard !isBusy, pendingDraftAction == nil else { return }
        guard isDirty else {
            switch action {
            case .reload:
                reloadDraftNow(discardedLocalChanges: false)
            case .installSystemComponents:
                installSystemComponentsNow(decision: nil)
            case .terminate:
                break
            }
            return
        }
        pendingDraftAction = action
        message = "当前工作副本有未保存修改；请选择保存、丢弃或取消"
    }

    private func reloadDraftNow(discardedLocalChanges: Bool) {
        let documentBeforeReload = rawJSON
        let sequenceBeforeReload = draftMutationSequence
        perform(message: "正在读取已保存配置…") {
            let snapshot = try await self.backend.loadConfiguration()
            guard self.draftMatches(
                document: documentBeforeReload,
                sequence: sequenceBeforeReload
            ) else {
                self.isDirty = true
                self.message = "重新载入期间产生的新修改已保留；当前工作副本未被替换"
                return
            }
            self.replaceDraft(with: snapshot)
            await self.refreshSubscriptionNodesIfAvailable()
            self.message = discardedLocalChanges
                ? "已丢弃本地修改并重新载入已保存配置"
                : "已读取已保存配置"
        }
    }

    private func saveThenReloadDraft() {
        let document = rawJSON
        let expectedRevision = savedRevision
        let draftSequence = draftMutationSequence
        perform(message: "正在保存并重新载入配置…") {
            do {
                let draftStayedAtSavedVersion = try await self.saveCurrentDraft(
                    document: document,
                    expectedRevision: expectedRevision,
                    draftSequence: draftSequence
                )
                guard draftStayedAtSavedVersion else {
                    self.message = "操作开始时的工作副本已保存；期间产生的新修改已保留，未继续重新载入"
                    return
                }
            } catch {
                if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                if self.recordRevisionConflict(error, operation: .save) { return }
                throw error
            }
            let snapshot = try await self.backend.loadConfiguration()
            guard self.draftMatches(document: document, sequence: draftSequence) else {
                self.isDirty = true
                self.message = "工作副本已保存；重新载入期间产生的新修改已保留"
                return
            }
            self.replaceDraft(with: snapshot)
            self.message = "工作副本已保存并重新载入"
        }
    }

    private func installSystemComponentsNow(decision: DraftGuardDecision?) {
        let document = rawJSON
        let expectedRevision = savedRevision
        let wasInstalled = systemComponentsInstalled
        let draftSequence = draftMutationSequence
        let repairing = systemComponentsNeedRepair || systemComponentsUpdateAvailable
        perform(message: repairing
                ? "正在修复 Steer 系统组件；macOS 将请求一次管理员授权…"
                : "正在安装 Steer 系统组件；macOS 将请求一次管理员授权…",
                errorTitle: repairing ? "修复系统组件失败" : "安装系统组件失败") {
            if decision == .save, wasInstalled {
                do {
                    let draftStayedAtSavedVersion = try await self.saveCurrentDraft(
                        document: document,
                        expectedRevision: expectedRevision,
                        draftSequence: draftSequence
                    )
                    guard draftStayedAtSavedVersion else {
                        self.message = "操作开始时的工作副本已保存；期间产生的新修改已保留，未继续安装"
                        return
                    }
                } catch {
                    if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                    if self.recordRevisionConflict(error, operation: .save) { return }
                    throw error
                }
            }

            try await self.backend.installSystemComponents()
            let components = await self.backend.componentStatus()
            self.updateComponentStatus(components)
            guard components.installed else {
                throw BackendClientError.processFailed("安装器已结束，但系统组件验收未通过。")
            }

            let installedSnapshot = try await self.backend.loadConfiguration()
            if decision == .save, !wasInstalled {
                do {
                    try await self.saveCurrentDraft(
                        document: document,
                        expectedRevision: installedSnapshot.revision,
                        draftSequence: draftSequence
                    )
                } catch {
                    if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                    if self.recordRevisionConflict(error, operation: .save) { return }
                    throw error
                }
            } else if decision != .save {
                if self.draftMatches(document: document, sequence: draftSequence) {
                    self.replaceDraft(with: installedSnapshot)
                } else {
                    if !wasInstalled {
                        self.savedDraftBaseline = installedSnapshot.document
                        self.savedRevision = installedSnapshot.revision
                        self.revisionConflict = nil
                    }
                    self.isDirty = true
                }
            }

            self.hasInitializedDraft = true
            self.installOverviewLifecycle(try await self.backend.overviewState())
            self.versions = try await self.backend.versions()
            self.subscriptionRuntime = try await self.backend.subscriptionStatuses()
            await self.refreshSubscriptionNodesIfAvailable()
            self.geositeNames = try await self.backend.geoCatalog(kind: "geosite")
            self.geoipNames = try await self.backend.geoCatalog(kind: "geoip")
            if self.isDirty {
                self.message = "系统组件\(repairing ? "修复" : "安装")完成；操作期间产生的新修改已保留，尚未保存"
                return
            }
            switch decision {
            case .save:
                self.message = "系统组件\(repairing ? "修复" : "安装")完成；当前工作副本已保存，运行配置未改变"
            case .discard:
                self.message = "系统组件\(repairing ? "修复" : "安装")完成；本地修改已丢弃并重新载入已保存配置"
            case .cancel:
                break
            case nil:
                self.message = "系统组件\(repairing ? "修复" : "安装")完成；已载入已保存配置"
            }
        }
    }

    private func saveBeforeTermination() {
        guard !isBusy else {
            finishTerminationIfNeeded(action: .terminate, allow: false)
            return
        }
        let document = rawJSON
        let expectedRevision = savedRevision
        let draftSequence = draftMutationSequence
        isBusy = true
        message = "正在保存工作副本；保存成功后退出…"
        Task {
            var allowTermination = false
            defer {
                self.isBusy = false
                self.finishTerminationIfNeeded(action: .terminate, allow: allowTermination)
            }
            do {
                allowTermination = try await self.saveCurrentDraft(
                    document: document,
                    expectedRevision: expectedRevision,
                    draftSequence: draftSequence
                )
                if !allowTermination {
                    self.message = "退出前的工作副本已保存；操作期间产生的新修改已保留，退出已取消"
                }
            } catch {
                if self.recordValidationFailure(error, document: document, sequence: draftSequence) {
                    return
                }
                if !self.recordRevisionConflict(error, operation: .save) {
                    self.message = "退出前保存失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func finishTerminationIfNeeded(action: DraftGuardAction, allow: Bool) {
        guard action == .terminate else { return }
        let reply = terminationReply
        terminationReply = nil
        reply?(allow)
    }

    var revisionConflictExplanation: String {
        guard let revisionConflict else { return "" }
        switch revisionConflict.operation {
        case .apply:
            return "服务器配置已在加载后发生变化。重新载入会丢弃本地修改；覆盖保存会保存并应用当前本地工作副本。"
        case .save:
            return "服务器配置已在加载后发生变化。重新载入会丢弃本地修改；覆盖保存只保存当前本地工作副本。"
        }
    }

    func keepLocalDraftAfterRevisionConflict() {
        guard revisionConflict != nil else { return }
        revisionConflict = nil
        isDirty = true
        message = "已保留本地工作副本；再次保存时仍会检查服务器配置是否变化"
    }

    func reloadSavedAfterRevisionConflict() {
        let documentBeforeReload = rawJSON
        let sequenceBeforeReload = draftMutationSequence
        revisionConflict = nil
        perform(message: "正在重新载入服务器配置…") {
            let snapshot = try await self.backend.loadConfiguration()
            guard self.draftMatches(
                document: documentBeforeReload,
                sequence: sequenceBeforeReload
            ) else {
                self.isDirty = true
                self.message = "重新载入期间产生的新修改已保留"
                return
            }
            self.replaceDraft(with: snapshot)
            self.subscriptionRuntime = try await self.backend.subscriptionStatuses()
            await self.refreshSubscriptionNodesIfAvailable()
            self.message = "已重新载入服务器配置；本地修改已丢弃"
        }
    }

    func overwriteAfterRevisionConflict() {
        guard let conflict = revisionConflict else { return }
        let document = rawJSON
        let draftSequence = draftMutationSequence
        revisionConflict = nil
        switch conflict.operation {
        case .apply:
            perform(message: "正在覆盖保存并应用…", errorTitle: "保存并应用失败", errorKind: .apply) {
                do {
                    try await self.applyCurrentDraft(
                        document: document,
                        expectedRevision: conflict.currentRevision,
                        draftSequence: draftSequence
                    )
                } catch {
                    if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                    if self.recordRevisionConflict(error, operation: .apply) { return }
                    throw error
                }
            }
        case .save:
            perform(message: "正在覆盖服务器配置…") {
                do {
                    try await self.saveCurrentDraft(
                        document: document,
                        expectedRevision: conflict.currentRevision,
                        draftSequence: draftSequence
                    )
                } catch {
                    if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                    if self.recordRevisionConflict(error, operation: conflict.operation) { return }
                    throw error
                }
            }
        }
    }

    func runProbe(kind: String, nodeID: String? = nil, routeID: String? = nil, download: Bool = false, batch: Bool = false) {
        guard pendingDraftAction == nil else { return }
        if (nodeID != nil || routeID != nil), isDirty {
            message = "请先保存或丢弃工作副本中的修改，再测试节点或路由"
            return
        }
        if let nodeID, nodeItems.first(where: { $0.identifier == nodeID })?.enabled == false {
            message = "已停用节点不能测试；请先启用并保存"
            return
        }
        if let routeID, draftItems(for: "routes").first(where: { $0.identifier == routeID })?.enabled == false {
            message = "已停用路由不能测试；请先启用并保存"
            return
        }
        let key = probeKey(kind: kind, nodeID: nodeID, routeID: routeID, download: download)
        let isOverview = nodeID == nil && routeID == nil
        guard !activeProbeKeys.contains(key) else { return }
        let revision = savedRevision
        if batch { batchKeys.insert(key) }
        activeProbeKeys.insert(key)
        if isOverview { message = "正在使用设备当前网络环境访问测试目标…" }
        ProbeQueue.forTest(download: download).enqueue { [weak self] in
            guard let self else { return }
            defer {
                if batch {
                    batchKeys.remove(key)
                    if batchKeys.isEmpty { stoppingBatchNodeProbes = false }
                }
                runningProbeKeys.remove(key)
                activeProbeKeys.remove(key)
            }
            guard !batch || !stoppingBatchNodeProbes,
                  isOverview || (!isDirty && savedRevision == revision && pendingDraftAction == nil) else { return }
            runningProbeKeys.insert(key)
            do {
                let result = try await backend.probe(kind: kind, nodeID: nodeID, routeID: routeID, download: download)
                guard isOverview || revision == savedRevision else { return }
                failedProbeRequests.remove(key)
                latestProbeResults[key] = result
                if isOverview {
                    message = result.ok
                        ? "连通性测试完成：\(result.summary)"
                        : "连通性测试失败：\(result.errorSummary)"
                }
            } catch {
                if isOverview {
                    message = "连通性测试失败，请检查测试地址和当前网络"
                } else if revision == savedRevision {
                    // Do not reload a stale snapshot over other in-flight results.
                    failedProbeRequests.insert(key)
                }
            }
        }
    }

    func stopRemainingNodeProbes() {
        guard isBatchNodeProbeRunning else { return }
        stoppingBatchNodeProbes = true
    }

    func runAllNodeProbes(download: Bool, nodeIDs: [String]) {
        guard pendingDraftAction == nil, !isDirty, !stoppingBatchNodeProbes else { return }
        let enabledIDs = Set(nodeItems.filter(\.enabled).map(\.identifier))
        for id in nodeIDs where enabledIDs.contains(id) {
            runProbe(kind: "speedtest", nodeID: id, download: download, batch: true)
        }
    }

    func probeInProgress(scope: String, objectID: String, download: Bool) -> Bool {
        activeProbeKeys.contains("\(scope):\(objectID):\(download ? "download" : "connect")")
    }

    func overviewProbeInProgress(_ kind: String) -> Bool {
        activeProbeKeys.contains("overview:\(kind)")
    }

    func overviewProbeSummary(_ kind: String) -> String {
        let key = "overview:\(kind)"
        guard let result = latestProbeResults[key] else { return "未测试" }
        let summary = result.ok ? result.summary : result.errorSummary
        return summary + (result.stale ? " · 已过期" : "")
    }

    func overviewProbeDetail(_ kind: String) -> String? {
        guard let result = latestProbeResults["overview:\(kind)"] else { return nil }
        return "上次 \(result.localizedTestedAt)\(result.stale ? " · 已过期" : "")"
    }

    func overviewProbeIsStale(_ kind: String) -> Bool {
        latestProbeResults["overview:\(kind)"]?.stale == true
    }

    private var probeTimeLabels: [String: String] = [:]
    private func timeLabel(_ result: ProbeLatestResult) -> String {
        if let text = probeTimeLabels[result.testedAt] { return text }
        if probeTimeLabels.count >= 512 { probeTimeLabels.removeAll(keepingCapacity: true) }
        let text = result.localizedTestedAt
        probeTimeLabels[result.testedAt] = text
        return text
    }

    func latestProbePresentation(scope: String, objectID: String, download: Bool) -> ProbeLatestPresentation? {
        let kind = download ? "download" : "connect"
        let key = "\(scope):\(objectID):\(kind)"
        if failedProbeRequests.contains(key) {
            return ProbeLatestPresentation(id: kind, text: "本次测速失败，请重试", compact: "失败", ok: false, stale: false)
        }
        guard let result = latestProbeResults[key] else { return nil }
        let outcome = result.ok ? "成功" : "失败"
        let metric = result.ok ? result.summary : result.errorSummary
        let label = download ? "下载" : "连接"
        let compact: String = {
            let base = result.ok ? (result.summary.isEmpty ? "成功" : result.summary) : "失败"
            return result.stale ? "\(base) (过期)" : base
        }()
        return ProbeLatestPresentation(
            id: kind,
            text: "\(label) · 上次 \(timeLabel(result)) · \(result.stale ? "已过期 · " : "")\(outcome) · \(metric)",
            compact: compact,
            ok: result.ok,
            stale: result.stale
        )
    }

    func nodeItemsSortedForDisplay(_ items: [DraftItem], mode: String, direction: String) -> [DraftItem] {
        guard mode != "default" else { return items }
        let orderedIDs = NodeDisplaySorting.sortedIDs(
            items.map(\.identifier), mode: mode, direction: direction,
            latestResults: Array(latestProbeResults.values)
        )
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.identifier, $0) })
        return orderedIDs.compactMap { byID[$0] }
    }

    private func installDiagnostics(_ diagnostics: ProbeDiagnostics) {
        diagnosticsWarnings = diagnostics.warnings
        diagnosticsDNSCapture = diagnostics.dnsCapture
    }

    private func installProbeResults(_ results: ProbeLatestResults) {
        diagnosticsWarnings = Array(Set(diagnosticsWarnings + results.warnings)).sorted()
        latestProbeResults = Dictionary(uniqueKeysWithValues: results.latestResults.map { ($0.id, $0) })
    }

    private func probeKey(kind: String, nodeID: String?, routeID: String?, download: Bool) -> String {
        nodeID.map { "nodes:\($0):\(download ? "download" : "connect")" }
            ?? routeID.map { "routes:\($0):\(download ? "download" : "connect")" }
            ?? "overview:\(kind)"
    }

    var subscriptionDownloadOptions: [SubscriptionDownloadOption] {
        let routes = draftItems(for: "routes")
        return routes.compactMap { item in
            guard item.enabled, let route = draftItemObject(for: "routes", at: item.index) else { return nil }
            let name = route["name"]?.stringValue ?? ""
            let label: String
            switch item.kind {
            case "direct": label = "直连"
            case "wireguard":
                let tunnel = route["tunnel"]?.stringValue
                let title = name.isEmpty ? referencedTitle(key: "wireguard_tunnels", identifier: tunnel) : name
                label = "WireGuard · " + (title.isEmpty ? item.identifier : title)
            case "single":
                let node = RouteNodePool.primaryNodeIDs(in: route).first
                let title = name.isEmpty ? referencedTitle(key: "nodes", identifier: node) : name
                label = "代理 · " + (title.isEmpty ? item.identifier : title)
            default: return nil
            }
            return SubscriptionDownloadOption(id: item.identifier, label: label, requiresConnection: item.kind != "direct")
        }
    }

    func subscriptionDownloadID(_ item: DraftItem) -> String {
        draftItemObject(for: "subscriptions", at: item.index)?["download_route"]?.stringValue ?? ""
    }

    func automaticDownloadID(id: String?, url: String) -> String {
        guard let id, let status = subscriptionStatus(id), status.url == url else { return "" }
        return status.automaticRoute ?? ""
    }

    func isFileSource(_ item: DraftItem) -> Bool {
        LocalSourceFile.isLocal(draftItemObject(for: "subscriptions", at: item.index)?["url"]?.stringValue ?? "")
    }

    func subscriptionDownloadLabel(_ item: DraftItem) -> String {
        if isFileSource(item) { return "本地文件" }
        let url = draftItemObject(for: "subscriptions", at: item.index)?["url"]?.stringValue ?? ""
        let chosen = subscriptionDownloadID(item)
        let id = chosen.isEmpty ? automaticDownloadID(id: item.identifier, url: url) : chosen
        guard !id.isEmpty else { return "自动" }
        guard let option = subscriptionDownloadOptions.first(where: { $0.id == id }) else { return "出口不可用" }
        return chosen.isEmpty ? "自动 · " + option.label : option.label
    }

    func downloadBlock(route: String, automatic: String) -> String? {
        let id = route.isEmpty ? automatic : route
        guard !id.isEmpty else { return nil }
        guard let option = subscriptionDownloadOptions.first(where: { $0.id == id }) else { return "请重新选择下载出口" }
        return option.requiresConnection && !isRunning ? "请先连接 Steer，再同步订阅" : nil
    }

    func downloadBlock(_ item: DraftItem) -> String? {
        let url = draftItemObject(for: "subscriptions", at: item.index)?["url"]?.stringValue ?? ""
        return downloadBlock(route: subscriptionDownloadID(item), automatic: automaticDownloadID(id: item.identifier, url: url))
    }

    func subscriptionScope(_ item: DraftItem) -> SubscriptionScope {
        SubscriptionScope(draftItemObject(for: "subscriptions", at: item.index) ?? [:])
    }

    var selectedRuleSource: String? {
        draftItems(for: "subscriptions").first { subscriptionScope($0).rules }?.identifier
    }

    var importedRuleSource: String? {
        let rules = parseDraft()?.objectValue?["rules"]?.arrayValue ?? []
        return rules.compactMap { $0.objectValue?["source_subscription"]?.stringValue }.first { !$0.isEmpty }
    }

    func selectRuleSource(_ id: String?) {
        guard canEditDraft, activeSubscriptionOperationIDs.isEmpty else { return }
        if let id, !draftItems(for: "subscriptions").contains(where: { $0.identifier == id && $0.enabled }) { return }
        guard id != selectedRuleSource else { return }
        let singleEdit = canStartSubscriptionEdit
        mutateCollection("subscriptions") { SubscriptionScope.selectRuleSource(id, in: &$0) }
        if singleEdit, let id { offerSubscriptionSync(id) }
    }

    func setSubscriptionNodes(_ item: DraftItem, enabled: Bool) {
        guard canEditDraft, activeSubscriptionOperationIDs.isEmpty,
              var object = draftItemObject(for: "subscriptions", at: item.index),
              object["id"]?.stringValue == item.identifier else { return }
        var scope = SubscriptionScope(object)
        let singleEdit = canStartSubscriptionEdit
        scope.nodes = enabled
        scope.write(to: &object)
        if replaceDraftItem(in: "subscriptions", at: item.index, object: object), singleEdit, enabled {
            offerSubscriptionSync(item.identifier)
        }
    }

    func subscriptionUpdateBlock(_ item: DraftItem) -> String? {
        if !item.enabled { return "订阅已停用" }
        if isDirty { return "请先保存或丢弃工作副本中的修改" }
        let scope = subscriptionScope(item)
        if !scope.nodes && !scope.rules { return "同步已暂停，请选择节点或规则" }
        if !activeSubscriptionOperationIDs.isEmpty { return "正在更新订阅" }
        return downloadBlock(item)
    }

    func refreshSubscriptionPage() async {
        guard !isBusy, activeSubscriptionOperationIDs.isEmpty else { return }
        if let statuses = try? await backend.subscriptionStatuses(), !Task.isCancelled, !isBusy, activeSubscriptionOperationIDs.isEmpty {
            subscriptionRuntime = statuses
            await refreshSubscriptionNodesIfAvailable()
            await refreshOverviewLifecycleIfAvailable()
            if !isDirty, let snapshot = try? await backend.loadConfiguration(),
               !isDirty, !isBusy, activeSubscriptionOperationIDs.isEmpty, snapshot.revision != savedRevision {
                replaceDraft(with: snapshot)
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
        let raw = url.absoluteString
        let now = Date()
        if let last = lastHandledIncomingURL,
           last.value == raw,
           now.timeIntervalSince(last.time) < 0.8 {
            return
        }
        lastHandledIncomingURL = (raw, now)
        if !hasInitializedDraft || initialStateLoadInProgress {
            queuedIncomingURL = url
            return
        }
        presentIncomingURL(url)
    }

    private func presentIncomingURL(_ url: URL) {
        switch IncomingSubscriptionImport.parse(url) {
        case let .failure(err):
            message = err.message
        case var .success(request):
            let match = findMatchingSubscriptionForImport(targetURL: request.url, suggestedName: request.suggestedName)
            request.matchedExistingID = match?.id
            request.matchedExistingName = match?.name
            selectedPage = .subscriptions
            pendingSubscriptionImport = request
        }
    }

    private static func subscriptionTokenDirectoryKey(_ urlString: String) -> String? {
        guard let comps = URLComponents(string: urlString),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased() else { return nil }
        let segments = comps.path.split(separator: "/").map(String.init)
        guard segments.count >= 3,
              let currentIdx = segments.lastIndex(of: "current"),
              currentIdx + 1 < segments.count - 1 else {
            return nil
        }
        let token = segments[currentIdx + 1]
        guard token.count >= 16 else { return nil }
        let portPart = comps.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(portPart)/\(segments[...currentIdx].joined(separator: "/"))/\(token)"
    }

    private func findMatchingSubscriptionForImport(targetURL: String, suggestedName: String) -> (id: String, name: String)? {
        let subs = (parseDraft()?.objectValue?["subscriptions"]?.arrayValue ?? []).compactMap(\.objectValue)
        if let exact = subs.first(where: { $0["url"]?.stringValue == targetURL }),
           let id = exact["id"]?.stringValue, !id.isEmpty {
            let name = exact["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (id, name.isEmpty ? id : name)
        }
        if let targetTokenKey = Self.subscriptionTokenDirectoryKey(targetURL),
           let sameToken = subs.first(where: {
               guard let existingURL = $0["url"]?.stringValue else { return false }
               return Self.subscriptionTokenDirectoryKey(existingURL) == targetTokenKey
           }),
           let id = sameToken["id"]?.stringValue, !id.isEmpty {
            let name = sameToken["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (id, name.isEmpty ? id : name)
        }
        let loweredName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !loweredName.isEmpty {
            let sameNamed = subs.filter {
                ($0["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "") == loweredName
            }
            if sameNamed.count == 1,
               let id = sameNamed[0]["id"]?.stringValue, !id.isEmpty {
                let name = sameNamed[0]["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? id
                return (id, name)
            }
        }
        return nil
    }

    func confirmIncomingSubscriptionImport(
        request: IncomingSubscriptionImport,
        name: String,
        mode: String,
        replaceExistingID: String?,
        saveAndSyncImmediately: Bool,
        applyNodes: Bool = true,
        downloadRoute: String? = nil
    ) {
        guard canEditDraft, var root = parseDraft()?.objectValue else { return }
        let cleanName = name
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? request.suggestedName : String(cleanName.prefix(120))
        let scope = SubscriptionScope(nodes: applyNodes, rules: mode == "policy")
        let wasDirtyBeforeImport = isDirty

        var subs = root["subscriptions"]?.arrayValue ?? []
        var targetID = ""

        if let replaceID = replaceExistingID,
           let idx = subs.firstIndex(where: { $0.objectValue?["id"]?.stringValue == replaceID }),
           var existing = subs[idx].objectValue {
            existing["enabled"] = .bool(true)
            existing["name"] = .string(finalName)
            existing["url"] = .string(request.url)
            if let downloadRoute {
                existing["download_route"] = downloadRoute.isEmpty ? nil : .string(downloadRoute)
            }
            scope.write(to: &existing)
            if (existing["update_interval"]?.stringValue ?? "").isEmpty {
                existing["update_interval"] = .string("6h")
            }
            subs[idx] = .object(existing)
            targetID = replaceID
        } else {
            let newID = uniqueGeneratedID(for: "subscriptions", in: root)
            var created: [String: JSONValue] = [
                "id": .string(newID),
                "enabled": .bool(true),
                "name": .string(finalName),
                "url": .string(request.url),
                "update_interval": .string("6h"),
            ]
            if let downloadRoute, !downloadRoute.isEmpty { created["download_route"] = .string(downloadRoute) }
            scope.write(to: &created)
            subs.append(.object(created))
            targetID = newID
        }

        if scope.rules { SubscriptionScope.selectRuleSource(targetID, in: &subs) }
        root["subscriptions"] = .array(subs)
        writeDraft(.object(root), context: "subscriptions")
        pendingSubscriptionImport = nil
        selectedPage = .subscriptions

        guard saveAndSyncImmediately, scope.nodes || scope.rules,
              !wasDirtyBeforeImport,
              systemComponentsInstalled,
              !savedRevision.isEmpty else {
            message = "已添加到草稿，保存后可在「来源」页同步"
            return
        }

        offerSubscriptionSync(targetID)
        saveAndSyncSubscription()
    }

    func saveAndSyncSubscription() {
        guard let targetID = subscriptionSyncTarget, canSaveDraft,
              activeSubscriptionOperationIDs.isEmpty, systemComponentsInstalled else { return }
        if let item = draftItems(for: "subscriptions").first(where: { $0.identifier == targetID }), let block = downloadBlock(item) {
            message = block
            return
        }
        let document = rawJSON
        let expectedRevision = savedRevision
        let draftSequence = draftMutationSequence
        isBusy = true
        message = "正在保存并同步来源…"
        Task {
            var didSave = false
            do {
                didSave = try await self.saveCurrentDraft(
                    document: document,
                    expectedRevision: expectedRevision,
                    draftSequence: draftSequence
                )
            } catch {
                self.isBusy = false
                if self.recordValidationFailure(error, document: document, sequence: draftSequence) { return }
                if self.recordRevisionConflict(error, operation: .save) { return }
                self.message = error.localizedDescription
                return
            }
            self.isBusy = false
            if didSave && !self.isDirty {
                self.updateSubscription(targetID)
            }
        }
    }

    func updateSubscription(_ id: String) {
        let operationID = "update:\(id)"
        guard pendingDraftAction == nil else { return }
        guard subscriptionStatus(id)?.enabled != false else {
            message = "已停用的来源不能更新；请先启用并保存配置"
            return
        }
        // The saved node inventory can be updated independently of a missing
        // or temporarily invalid draft. The backend checks the saved scope.
        let item = draftItems(for: "subscriptions").first(where: { $0.identifier == id })
        let scope = item.map(subscriptionScope) ?? SubscriptionScope(nodes: true, rules: subscriptionStatus(id)?.isPolicyMode == true)
        guard item?.enabled != false, scope.nodes || scope.rules else {
            message = "来源已暂停，请先启用并选择要同步的内容"
            return
        }
        if let item, let block = downloadBlock(item) {
            message = block
            return
        }
        let policyMode = scope.rules || subscriptionStatus(id)?.isPolicyMode == true
        if policyMode && isDirty {
            message = "同步完整策略订阅前，请先保存或丢弃工作副本中的未保存修改"
            return
        }
        guard activeSubscriptionOperationIDs.insert(operationID).inserted else { return }
        let savedEnabledBefore = overviewLifecycle.saved.enabled
        message = "正在同步来源…"
        Task {
            defer { activeSubscriptionOperationIDs.remove(operationID) }
            var failure: Error?
            do {
                try await backend.updateSubscription(id: id)
            } catch {
                failure = error
            }
            await refreshAfterSubscriptionStoreChange()
            let enabledPromoted = !savedEnabledBefore && overviewLifecycle.saved.enabled
            if (policyMode || enabledPromoted) && !isDirty {
                if let snapshot = try? await backend.loadConfiguration(),
                   !isDirty, snapshot.revision != savedRevision {
                    replaceDraft(with: snapshot)
                    if overviewLifecycle.saved.available {
                        validation = overviewLifecycle.saved.validation
                    }
                    schedulePendingDiffRefresh()
                }
            }
            if let failure {
                let latest = (failure as? LocalSourceFile.Failure)?.errorDescription ?? subscriptionStatus(id)?.failureHint
                let summary = latest ?? subscriptionNodeFailureText(failure)
                message = "来源更新失败：\(summary)"
                return
            }
            let status = subscriptionStatus(id)
            let detail = [scope.nodes ? status?.inventorySummary : nil, scope.rules ? status?.policySummary : nil]
                .compactMap { $0 }.joined(separator: " · ")
            if !scope.rules && !isRunning {
                message = "来源节点已更新，当前运行配置未改变。仍被路由引用的失效节点已自动保留。" + detail
                return
            }
            let result = !isRunning ? "已保存，下次连接生效" :
                overviewLifecycle.pendingApply ? "已保存，请检查待应用的变更" : "已同步，当前配置已生效"
            message = detail.isEmpty ? result : result + " · " + detail
        }
    }

    private func refreshAfterSubscriptionStoreChange(refreshNodes: Bool = true) async {
        if let statuses = try? await backend.subscriptionStatuses() {
            subscriptionRuntime = statuses
        }
        if refreshNodes { await refreshSubscriptionNodesIfAvailable() }
        await refreshOverviewLifecycleIfAvailable()
        if !isDirty, overviewLifecycle.saved.available {
            validation = overviewLifecycle.saved.validation
        }
    }

    /// Removes one stale subscription node. Unsaved changes never block it;
    /// only routes that still use the node do, in the draft or in the Saved
    /// configuration (from the subscription status). A blocked cleanup lists
    /// those routes and does not reach the backend.
    func cleanSubscriptionNode(subscriptionID: String, nodeID: String) {
        let operationID = "clean:\(subscriptionID):\(nodeID)"
        guard pendingDraftAction == nil else { return }
        let action = SteerUISpec.subscriptionNodeActionLabel("clean")
        let routes = routesUsingSubscriptionNode(subscriptionID: subscriptionID, nodeID: nodeID)
        if !routes.isEmpty {
            message = SteerUISpec.subscriptionNodeErrorText(code: "NODE_STILL_REFERENCED", routes: routes, fallback: "")
            subscriptionNodeError = message
            return
        }
        guard activeSubscriptionOperationIDs.insert(operationID).inserted else { return }
        subscriptionNodeError = ""
        message = "正在\(action)已失效节点…"
        Task {
            defer { activeSubscriptionOperationIDs.remove(operationID) }
            var failure: Error?
            do {
                try await backend.cleanSubscription(id: subscriptionID, nodeID: nodeID)
            } catch {
                failure = error
            }
            await refreshAfterSubscriptionStoreChange()
            if let failure {
                message = "\(action)失败：\(subscriptionNodeFailureText(failure))"
                subscriptionNodeError = message
            } else {
                message = SteerUISpec.subscriptionNodeMessage("cleaned")
            }
        }
    }

    /// Display names of the routes that still use a subscription node: routes
    /// of the draft and, for a stale node, the Saved routes its subscription
    /// status lists. Empty when the node may be cleaned up.
    func routesUsingSubscriptionNode(subscriptionID: String, nodeID: String) -> [String] {
        var routeIDs = nodeReferences(nodeID)
            .filter { $0.sourceObjectType == "route" }
            .map(\.sourceID)
        var savedNames: [String: String] = [:]
        let saved = subscriptionStatus(subscriptionID)?.stale.first { $0.id == nodeID }?.referencedBy ?? []
        for reference in saved where reference.objectType == "route" {
            routeIDs.append(reference.id)
            if let name = reference.name, !name.isEmpty { savedNames[reference.id] = name }
        }
        return routeDisplayNames(routeIDs, savedNames: savedNames)
    }

    /// Route names for messages: the draft's route title first, then the
    /// Saved name, then the ID. Duplicates are listed once.
    private func routeDisplayNames(_ routeIDs: [String], savedNames: [String: String] = [:]) -> [String] {
        let routes = draftItems(for: "routes")
        var names: [String] = []
        for routeID in routeIDs {
            let name = routes.first { $0.identifier == routeID }?.title ?? savedNames[routeID] ?? routeID
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    func subscriptionOperationInProgress(_ id: String) -> Bool {
        activeSubscriptionOperationIDs.contains { $0.hasPrefix("update:\(id)") || $0.hasPrefix("clean:\(id):") }
    }

    func subscriptionNodeOperationInProgress(_ item: DraftItem) -> Bool {
        guard let source = item.sourceSubscription else { return false }
        return activeSubscriptionOperationIDs.contains("node:\(source):\(item.identifier)")
            || activeSubscriptionOperationIDs.contains("clean:\(source):\(item.identifier)")
    }

    /// Enables or disables one stored subscription node. Only the node store is
    /// written; the draft and the Saved configuration document stay as they are.
    func setSubscriptionNodeEnabled(_ item: DraftItem, enabled: Bool) {
        guard pendingDraftAction == nil, item.subscriptionOwned,
              let subscriptionID = item.sourceSubscription else { return }
        let operationID = "node:\(subscriptionID):\(item.identifier)"
        guard activeSubscriptionOperationIDs.insert(operationID).inserted else { return }
        let action = SteerUISpec.subscriptionNodeActionLabel(enabled ? "enable" : "disable")
        subscriptionNodeError = ""
        message = "正在\(action)订阅节点 \(item.title)…"
        Task {
            defer { activeSubscriptionOperationIDs.remove(operationID) }
            do {
                installSubscriptionNodeInventory(try await backend.setSubscriptionNodeEnabled(
                    subscriptionID: subscriptionID, nodeID: item.identifier, enabled: enabled
                ))
                await refreshAfterSubscriptionStoreChange(refreshNodes: false)
                message = "已\(action)订阅节点 \(item.title)"
            } catch {
                await refreshAfterSubscriptionStoreChange()
                message = "\(action)订阅节点失败：\(subscriptionNodeFailureText(error))"
                subscriptionNodeError = message
            }
        }
    }

    /// "Copy to my nodes": adds the shared manual copy of a subscription node
    /// to the draft as a new manual node with an automatically generated ID.
    /// The subscription node and routes are not changed. Returns the new item.
    @discardableResult
    func copySubscriptionNodeToManual(_ item: DraftItem) -> DraftItem? {
        guard canEditDraft, item.subscriptionOwned,
              let subscriptionID = item.sourceSubscription,
              var copy = subscriptionNodeInventory.node(
                  subscriptionID: subscriptionID, nodeID: item.identifier
              )?.manualCopy else { return nil }
        let existing = Set(nodeItems.map(\.identifier))
        var identifier = SteerUISpec.generatedID(for: "nodes")
        while existing.contains(identifier) { identifier = SteerUISpec.generatedID(for: "nodes") }
        copy["id"] = .string(identifier)
        guard appendDraftItem(to: "nodes", object: copy),
              let copied = draftItems(for: "nodes").first(where: { $0.identifier == identifier }) else { return nil }
        message = "已将 \(item.title) \(SteerUISpec.subscriptionNodeActionLabel("copy_to_manual"))；保存后生效"
        return copied
    }

    /// The shared reason for a failed subscription node operation. Route
    /// names for NODE_STILL_REFERENCED come from the error's validation.
    private func subscriptionNodeFailureText(_ error: Error) -> String {
        guard let backendError = error as? BackendClientError,
              case let .subscriptionOperationFailed(code, detail, validation) = backendError else {
            return error.localizedDescription
        }
        let routeIDs = (validation?.errors ?? []).filter { $0.objectType == "route" }.compactMap(\.objectID)
        return SteerUISpec.subscriptionNodeErrorText(code: code, routes: routeDisplayNames(routeIDs), fallback: detail)
    }

    /// Re-reads the stored subscription nodes, which the subscription timer
    /// may change at any time. Does nothing before the first load.
    func refreshSubscriptionNodes() {
        guard hasInitializedDraft, systemComponentsInstalled, pendingDraftAction == nil else { return }
        Task { await refreshSubscriptionNodesIfAvailable() }
    }

    private func refreshSubscriptionNodesIfAvailable() async {
        subscriptionNodeInventorySequence &+= 1
        let sequence = subscriptionNodeInventorySequence
        do {
            let inventory = try await backend.subscriptionNodes()
            // A newer read or a node operation result already replaced it.
            guard sequence == subscriptionNodeInventorySequence else { return }
            if subscriptionNodeInventory != inventory {
                subscriptionNodeInventory = inventory
            }
            if !subscriptionNodeError.isEmpty {
                subscriptionNodeError = ""
            }
        } catch {
            guard sequence == subscriptionNodeInventorySequence else { return }
            subscriptionNodeError = "\(SteerUISpec.subscriptionNodeMessage("load_failed"))：\(subscriptionNodeFailureText(error))"
        }
    }

    private func installSubscriptionNodeInventory(_ inventory: SubscriptionNodeInventory) {
        subscriptionNodeInventorySequence &+= 1
        if subscriptionNodeInventory != inventory {
            subscriptionNodeInventory = inventory
        }
    }

    func subscriptionStatus(_ id: String) -> SubscriptionRuntimeStatus? {
        subscriptionRuntime.first { $0.id == id }
    }

    func routeSelector(in object: [String: JSONValue], includeSmartSwitch: Bool = false) -> RouteSelector? {
        guard object["kind"]?.stringValue == "selector",
              let id = object["id"]?.stringValue, !id.isEmpty else { return nil }
        let routes = parseDraft()?.objectValue?["routes"]?.arrayValue ?? []
        let members = (object["members"]?.arrayValue ?? []).map { value -> RouteSelector.Member in
            let memberID = value.stringValue ?? ""
            let tag = "steer-route-\(memberID)"
            guard !memberID.isEmpty, memberID != id,
                  let route = routes.first(where: { $0.objectValue?["id"]?.stringValue == memberID })?.objectValue else {
                return .init(tag: tag, label: "不可用 · \(memberID)", enabled: false)
            }
            let name = route["name"]?.stringValue ?? ""
            let label: String
            switch route["kind"]?.stringValue {
            case "direct":
                label = "直连 (DIRECT)"
            case "wireguard":
                let tunnel = route["tunnel"]?.stringValue ?? ""
                let title = name.isEmpty ? referencedTitle(key: "wireguard_tunnels", identifier: tunnel) : name
                label = "WireGuard · \(title.isEmpty ? memberID : title)"
            case "single":
                let node = RouteNodePool.primaryNodeIDs(in: route).first
                let title = name.isEmpty ? referencedTitle(key: "nodes", identifier: node) : name
                label = "代理 · \(title.isEmpty ? memberID : title)"
            default:
                return .init(tag: tag, label: "不可用 · \(memberID)", enabled: false)
            }
            let enabled = route["enabled"]?.boolValue ?? true
            return .init(tag: tag, label: label, enabled: enabled && RouteNodePool.udpNodeIDs(in: route).isEmpty)
        }
        let byName = Dictionary(grouping: members, by: \.label)
        var distinct = members.map { member -> RouteSelector.Member in
            guard (byName[member.label]?.count ?? 0) > 1 else { return member }
            let id = member.tag.dropFirst("steer-route-".count)
            return .init(tag: member.tag, label: "\(member.label) · \(id)", enabled: member.enabled)
        }
        let autos = selectorAutos(for: id, udp: false)
        if includeSmartSwitch {
            for auto in autos {
                distinct.append(.init(tag: auto.compiledTag, label: auto.strategyLabel, enabled: true, isVirtual: true))
            }
        }
        return RouteSelector(
            group: "steer-route-\(id)",
            members: distinct,
            hasSmartSwitch: !autos.isEmpty,
            smartDefault: autos.contains(where: \.defaultAuto)
        )
    }

    var ruleOutlets: [RuleOutlet] {
        let routes = draftItems(for: "routes")
        var order: [String] = []
        var rulesByRoute: [String: [DraftItem]] = [:]
        for rule in draftItems(for: "rules") {
            guard let id = draftItemObject(for: "rules", at: rule.index)?["route"]?.stringValue else { continue }
            if rulesByRoute[id] == nil { order.append(id) }
            rulesByRoute[id, default: []].append(rule)
        }

        // A proxy pool referenced only through a mixed selector is still switchable.
        for parent in order {
            guard let route = routes.first(where: { $0.identifier == parent && $0.enabled && $0.kind == "selector" }),
                  let members = draftItemObject(for: "routes", at: route.index)?["members"]?.arrayValue else { continue }
            for member in members {
                guard let id = member.stringValue, routes.contains(where: { $0.identifier == id && $0.kind == "single" }) else { continue }
                if rulesByRoute[id] == nil { order.append(id) }
                for rule in rulesByRoute[parent] ?? [] where rulesByRoute[id]?.contains(rule) != true {
                    rulesByRoute[id, default: []].append(rule)
                }
            }
        }

        let nodes = Dictionary(nodeItems.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        var controls: [RuleOutlet] = []
        for id in order {
            guard let route = routes.first(where: { $0.identifier == id }),
                  let object = draftItemObject(for: "routes", at: route.index),
                  let rules = rulesByRoute[id] else { continue }
            let active = rules.filter(\.enabled)
            let sameName = routes.filter { $0.title == route.title }
            let ordinal = (sameName.firstIndex(of: route) ?? 0) + 1
            let title = sameName.count > 1 ? "\(route.title) (\(ordinal))" : route.title
            func add(_ selector: RouteSelector, suffix: String = "", defaultTag: String? = nil) {
                let initial = defaultTag.flatMap { tag in selector.members.first { $0.tag == tag } } ?? selector.members.first
                controls.append(RuleOutlet(
                    title: title + suffix, rules: active.map(\.title), selector: selector,
                    defaultTag: initial?.tag, defaultLabel: initial?.label ?? "未配置", enabled: route.enabled && !active.isEmpty
                ))
            }
            if let selector = routeSelector(in: object, includeSmartSwitch: true) {
                let defaultSmart = selectorAutos(for: id, udp: false).first(where: \.defaultAuto)
                add(selector, defaultTag: defaultSmart?.compiledTag)
            } else if route.kind == "single" {
                let group = "steer-route-\(id)"
                let urltestDefault = object["selection"]?.stringValue == "auto"
                let primary = RouteNodePool.primaryNodeIDs(in: object)
                let udp = RouteNodePool.udpNodeIDs(in: object)
                if primary.count > 1 {
                    let smarts = selectorAutos(for: id, udp: false)
                    let defaultTag = smarts.first(where: \.defaultAuto)?.compiledTag ?? (urltestDefault ? "\(group)-auto" : nil)
                    add(.nodePool(group: group, ids: primary, nodes: nodes, smartAutos: smarts), defaultTag: defaultTag)
                }
                if udp.count > 1 {
                    let udpGroup = "\(group)-udp"
                    let smarts = selectorAutos(for: id, udp: true)
                    let defaultTag = smarts.first(where: \.defaultAuto)?.compiledTag ?? (urltestDefault ? "\(udpGroup)-auto" : nil)
                    add(.nodePool(group: udpGroup, ids: udp, nodes: nodes, smartAutos: smarts), suffix: " · UDP", defaultTag: defaultTag)
                }
            }
        }
        return controls
    }

    func selectorCandidates(excluding id: String) -> [DraftItem] {
        draftItems(for: "routes").filter { item in
            guard item.identifier != id, item.enabled, ["direct", "wireguard", "single"].contains(item.kind),
                  let route = draftItemObject(for: "routes", at: item.index) else { return false }
            return RouteNodePool.udpNodeIDs(in: route).isEmpty
        }
    }

    func selectorProblem(in object: [String: JSONValue]) -> String? {
        if let id = object["id"]?.stringValue, !RouteNodePool.udpNodeIDs(in: object).isEmpty,
           isSelectorMember(id) {
            return "出口组成员不能设置独立 UDP 节点"
        }
        guard object["kind"]?.stringValue == "selector" else { return nil }
        guard let selector = routeSelector(in: object) else { return "出口组缺少标识" }
        return selector.memberProblem
    }

    func isSelectorMember(_ id: String) -> Bool {
        let routes = parseDraft()?.objectValue?["routes"]?.arrayValue ?? []
        return routes.contains { value in
            guard let route = value.objectValue, route["kind"]?.stringValue == "selector" else { return false }
            return route["members"]?.arrayValue?.contains { $0.stringValue == id } == true
        }
    }

    private func draftItemKind(for collection: String, object: [String: JSONValue]) -> String {
        if let value = object["type"]?.stringValue { return value }
        if let value = object["kind"]?.stringValue { return value }
        if let value = object["protocol"]?.stringValue { return value }
        if let value = object["format"]?.stringValue { return value }
        if collection == "subscriptions" { return object["mode"]?.stringValue ?? "nodes" }
        return object["default"]?.boolValue == true ? "default" : ""
    }

    func draftItems(for key: String) -> [DraftItem] {
        guard let root = parseDraft()?.objectValue else { return [] }
        if let cached = cachedDraftItems[key] { return cached }
        guard
              case let .array(values)? = root[key] else { return [] }
        let items: [DraftItem] = values.enumerated().map { index, value in
            let object = value.objectValue ?? [:]
            let identifier = object["id"]?.stringValue ?? "item-\(index + 1)"
            let name = object["name"]?.stringValue ?? ""
            let enabled = object["enabled"]?.boolValue ?? true
            let kind = draftItemKind(for: key, object: object)
            let detail = draftItemDetail(key: key, object: object)
            return DraftItem(
                id: "\(key):\(identifier)", index: index, identifier: identifier,
                title: name.isEmpty ? draftItemFallbackTitle(key: key, kind: kind) : name, kind: kind,
                detail: detail, enabled: enabled,
                subscriptionOwned: false,
                sourceSubscription: key == "nodes" ? nil : object["source_subscription"]?.stringValue,
                pinnedStale: false,
                serverIP: object["server"]?.stringValue.flatMap(IPRegion.literal),
                nodeDomain: key == "nodes" ? NodeRegionCache.domain(object["server"]?.stringValue) : nil
            )
        }
        cachedDraftItems[key] = items
        return items
    }

    /// Policy ownership is independent from the read-only subscription node inventory.
    func policySourceLabel(_ item: DraftItem) -> String? {
        guard !item.subscriptionOwned, let source = item.sourceSubscription, !source.isEmpty else { return nil }
        guard let sub = draftItems(for: "subscriptions").first(where: { $0.identifier == source }) else {
            return "订阅已移除"
        }
        return "订阅 · " + sub.title
    }

    /// Read-only items for the stored nodes of the subscriptions in the draft,
    /// in subscription order. `index` is the position within the subscription.
    /// Nodes of a subscription removed from the draft are left out: saving
    /// the draft deletes them.
    var subscriptionNodeItems: [DraftItem] {
        guard parseDraft() != nil else { return [] }
        if let cached = cachedSubscriptionNodeItems { return cached }
        let configured = Set(draftItems(for: "subscriptions").map(\.identifier))
        let items = subscriptionNodeInventory.subscriptions
            .filter { configured.contains($0.id) }
            .flatMap { group in
                group.nodes.enumerated().map { index, node in
                    let name = node.object["name"]?.stringValue ?? ""
                    let kind = node.object["type"]?.stringValue ?? ""
                    return DraftItem(
                        id: "subscription-nodes:\(group.id):\(node.id)", index: index, identifier: node.id,
                        title: name.isEmpty ? draftItemFallbackTitle(key: "nodes", kind: kind) : name,
                        kind: kind, detail: draftItemDetail(key: "nodes", object: node.object),
                        enabled: node.enabled, subscriptionOwned: true,
                        sourceSubscription: group.id, pinnedStale: node.pinnedStale,
                        serverIP: node.object["server"]?.stringValue.flatMap(IPRegion.literal),
                        nodeDomain: NodeRegionCache.domain(node.object["server"]?.stringValue)
                    )
                }
            }
        cachedSubscriptionNodeItems = items
        return items
    }

    /// Every node a route can use: the draft's manual nodes followed by the
    /// stored subscription nodes.
    var nodeItems: [DraftItem] {
        let manual = draftItems(for: "nodes")
        if let cached = cachedNodeItems { return cached }
        let items = manual + subscriptionNodeItems
        cachedNodeItems = items
        return items
    }

    var nodeCount: Int { nodeItems.count }

    /// Enabled nodes a single route can select, grouped as on the Nodes page.
    var routeNodeCandidateGroups: [(id: String, title: String, items: [DraftItem])] {
        let enabled = nodeItems.filter(\.enabled)
        var groups = [(id: "_manual", title: "手动节点", items: enabled.filter { !$0.subscriptionOwned })]
        for subscription in draftItems(for: "subscriptions") {
            let items = enabled.filter { $0.sourceSubscription == subscription.identifier }
            groups.append((id: subscription.identifier, title: subscription.title, items: items))
        }
        return groups.filter { !$0.items.isEmpty }
    }

    /// The full node object for a manual or subscription node item.
    func nodeObject(for item: DraftItem) -> [String: JSONValue]? {
        guard item.subscriptionOwned else { return draftItemObject(for: "nodes", at: item.index) }
        guard let source = item.sourceSubscription else { return nil }
        return subscriptionNodeInventory.node(subscriptionID: source, nodeID: item.identifier)?.object
    }

    /// Routes in the draft that use a node, manual or from a subscription.
    func nodeReferences(_ identifier: String) -> [UIObjectReference] {
        guard let root = parseDraft()?.objectValue else { return [] }
        return SteerUISpec.inboundReferences(root: root, targetCollection: "nodes", targetID: identifier)
    }

    func draftItemObject(for key: String, at index: Int) -> [String: JSONValue]? {
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key], values.indices.contains(index) else { return nil }
        return values[index].objectValue
    }

    func draftReferenceLabel(_ item: DraftItem, in collection: String) -> String {
        let items = collection == "nodes" ? nodeItems : draftItems(for: collection)
        let sameTitle = items.filter { $0.title == item.title }
        guard sameTitle.count > 1 else { return item.title }
        var qualifiers: [String] = []
        if !item.detail.isEmpty { qualifiers.append(item.detail) }
        if collection == "nodes", let source = item.sourceSubscription {
            qualifiers.append("订阅 \(referencedTitle(key: "subscriptions", identifier: source))")
        }
        let ordinal = (sameTitle.firstIndex(where: { $0.id == item.id }) ?? 0) + 1
        qualifiers.append("同名项 \(ordinal)")
        return ([item.title] + qualifiers).joined(separator: " · ")
    }

    func nodeReferenceProblem(_ identifier: String) -> String? {
        guard !identifier.isEmpty else { return "未选择节点" }
        guard let node = nodeItems.first(where: { $0.identifier == identifier }) else {
            return "节点不存在"
        }
        return node.enabled ? nil : "节点已停用"
    }

    func routeDetourProblem(routeID: String, detourID: String) -> String? {
        guard !detourID.isEmpty else { return nil }
        guard let detour = draftItems(for: "routes").first(where: { $0.identifier == detourID }) else {
            return "前置路由不存在"
        }
        guard detour.kind == "single" else { return "前置路由必须是单节点路由" }
        guard detour.enabled else { return "前置路由已停用" }
        if let problem = routeChainProblem(startingAt: detourID) { return "前置链无效：\(problem)" }
        return routeDetourWouldCycle(routeID: routeID, detourID: detourID) ? "前置链存在循环引用" : nil
    }

    func routeDetourCandidates(editingRouteID: String) -> [DraftItem] {
        draftItems(for: "routes").filter { route in
            route.kind == "single" && route.enabled && route.identifier != editingRouteID
                && routeDetourProblem(routeID: editingRouteID, detourID: route.identifier) == nil
        }
    }

    func routeDetourWouldCycle(routeID: String, detourID: String) -> Bool {
        guard !routeID.isEmpty, !detourID.isEmpty else { return false }
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root["routes"] else { return false }
        var graph: [String: String] = [:]
        for value in values {
            guard let object = value.objectValue,
                  let identifier = object["id"]?.stringValue else { continue }
            graph[identifier] = object["detour"]?.stringValue ?? ""
        }
        graph[routeID] = detourID
        var visited = Set<String>()
        var current = routeID
        while let next = graph[current], !next.isEmpty {
            guard visited.insert(current).inserted else { return true }
            current = next
        }
        return !visited.insert(current).inserted
    }

    private func routeChainProblem(startingAt identifier: String) -> String? {
        guard let root = parseDraft()?.objectValue,
              case let .array(routeValues)? = root["routes"] else { return "路由不存在" }
        var routes: [String: [String: JSONValue]] = [:]
        for value in routeValues {
            guard let object = value.objectValue, let id = object["id"]?.stringValue else { continue }
            routes[id] = object
        }
        let nodes = Set(nodeItems.filter(\.enabled).map(\.identifier))
        var visited = Set<String>()
        var current = identifier
        while !current.isEmpty {
            guard visited.insert(current).inserted else { return "路由链存在循环引用" }
            guard let route = routes[current] else { return "路由不存在" }
            guard route["kind"]?.stringValue == "single" else { return "前置路由不是单节点路由" }
            guard route["enabled"]?.boolValue ?? true else { return "前置路由已停用" }
            let primary = RouteNodePool.primaryNodeIDs(in: route)
            let udp = RouteNodePool.udpNodeIDs(in: route)
            guard !primary.isEmpty,
                  primary.allSatisfy(nodes.contains),
                  udp.allSatisfy(nodes.contains) else { return "路由节点缺失或已停用" }
            current = route["detour"]?.stringValue ?? ""
        }
        return nil
    }

    func wireGuardAllowedIPs(routeID:String) -> [String] {
        guard let root=parseDraft()?.objectValue,
              let route=(root["routes"]?.arrayValue ?? []).compactMap(\.objectValue).first(where: { $0["id"]?.stringValue == routeID }),
              let tunnelID=route["tunnel"]?.stringValue,
              let tunnel=(root["wireguard_tunnels"]?.arrayValue ?? []).compactMap(\.objectValue).first(where: { $0["id"]?.stringValue == tunnelID }) else { return [] }
        return (tunnel["peers"]?.arrayValue ?? []).flatMap { ($0.objectValue?["allowed_ips"]?.arrayValue ?? []).compactMap(\.stringValue) }
    }

    func previewWireGuard(_ document: String) async throws -> WireGuardImportResult {
        try await backend.parseWireGuard(document: document)
    }

    func importWireGuard(_ imported: WireGuardImportResult, name: String, createRule: Bool) -> Bool {
        guard canEditDraft, var root = parseDraft()?.objectValue,
              var tunnel = imported.tunnel.objectValue else { return false }
        let tunnelID = uniqueGeneratedID(for: "wireguard_tunnels", in: root)
        let routeID = uniqueGeneratedID(for: "routes", in: root)
        let ruleID = uniqueGeneratedID(for: "rules", in: root)
        let displayName = name.isEmpty ? "WireGuard" : name
        tunnel["id"] = .string(tunnelID)
        tunnel["name"] = .string(displayName)
        var tunnels = root["wireguard_tunnels"]?.arrayValue ?? []
        tunnels.append(.object(tunnel)); root["wireguard_tunnels"] = .array(tunnels)
        var routes = root["routes"]?.arrayValue ?? []
        routes.append(.object([
            "id": .string(routeID),
            "enabled": .bool(true),
            "name": .string(displayName),
            "kind": .string("wireguard"),
            "tunnel": .string(tunnelID),
        ]))
        root["routes"] = .array(routes)
        if createRule {
            var rules = root["rules"]?.arrayValue ?? []
            guard let index = rules.firstIndex(where: { $0.objectValue?["default"]?.boolValue == true }),
                  let dns = rules[index].objectValue?["dns_profile"] else { return false }
            rules.insert(.object([
                "id": .string(ruleID),
                "enabled": .bool(true),
                "default": .bool(false),
                "name": .string("\(displayName) AllowedIPs"),
                "route": .string(routeID),
                "dns_profile": dns,
                "allowed_ips": .bool(true),
            ]), at: index)
            root["rules"] = .array(rules)
        }
        writeDraft(.object(root), context: "wireguard_tunnels")
        return true
    }

    func quickRuleUnavailableReason(for connection: LiveConnectionItem, direct: Bool) -> String? {
        guard canEditDraft else { return "当前操作尚未完成，暂不可修改规则" }
        guard draftSyntaxError == nil, parseDraft()?.objectValue != nil else {
            return "当前 JSON 配置格式有误，无法添加规则"
        }
        guard quickRuleMatch(for: connection) != nil else {
            return "该连接缺少可用的目标域名或 IP"
        }
        guard draftItems(for: "dns_profiles").contains(where: \.enabled) else {
            return "请先添加并启用至少一个 DNS Profile"
        }
        if direct {
            guard draftItems(for: "routes").contains(where: { $0.enabled && $0.kind == "direct" }) else {
                return "未找到已启用的直连路由"
            }
        } else {
            guard draftItems(for: "routes").contains(where: {
                $0.enabled && ($0.kind == "single" || $0.kind == "wireguard")
            }) else {
                return "请先添加并启用至少一条代理或 WireGuard 路由"
            }
        }
        return nil
    }

    @discardableResult
    func createQuickRule(for connection: LiveConnectionItem, direct: Bool) -> Bool {
        if let reason = quickRuleUnavailableReason(for: connection, direct: direct) {
            message = reason
            return false
        }
        guard let root = parseDraft()?.objectValue,
              let match = quickRuleMatch(for: connection),
              let dnsID = draftItems(for: "dns_profiles").first(where: \.enabled)?.identifier else {
            return false
        }
        let routes = draftItems(for: "routes")
        let routeID: String?
        if direct {
            routeID = routes.first(where: { $0.enabled && $0.kind == "direct" })?.identifier
        } else {
            routeID = routes.first(where: { $0.enabled && ($0.kind == "single" || $0.kind == "wireguard") })?.identifier
        }
        guard let routeID else { return false }

        let ruleID = uniqueGeneratedID(for: "rules", in: root)
        let ruleObject = SteerUISpec.creationObject(
            for: "rules",
            id: ruleID,
            overrides: [
                "enabled": .bool(true),
                "default": .bool(false),
                "name": .string("\(direct ? "直连" : "代理") \(match.target)"),
                "dns_profile": .string(dnsID),
                "route": .string(routeID),
                match.field: .array([.string(match.expression)]),
            ]
        )
        guard appendDraftItem(to: "rules", object: ruleObject) else { return false }
        message = "已添加\(direct ? "直连" : "代理")规则「\(match.target)」到工作副本；保存并应用后生效"
        return true
    }

    private func quickRuleMatch(for connection: LiveConnectionItem) -> (field: String, expression: String, target: String)? {
        var host = connection.host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        if !host.isEmpty {
            if let cidr = ipCIDRLiteral(host) {
                return ("ip_match", cidr, host)
            }
            return ("domain_match", "full:\(host)", host)
        }
        let ip = connection.destinationIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ip.isEmpty, let cidr = ipCIDRLiteral(ip) {
            return ("ip_match", cidr, ip)
        }
        return nil
    }

    private func ipCIDRLiteral(_ value: String) -> String? {
        let stripped = value.split(separator: "%", maxSplits: 1).first.map(String.init) ?? value
        var ipv4 = in_addr()
        if stripped.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return "\(stripped)/32"
        }
        var ipv6 = in6_addr()
        if stripped.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return "\(stripped)/128"
        }
        return nil
    }

    private func uniqueGeneratedID(for collection: String, in root: [String: JSONValue]? = nil) -> String {
        let source = root ?? parseDraft()?.objectValue ?? [:]
        var used = Set<String>()
        for key in ["main", "bootstrap"] {
            if let id = source[key]?.objectValue?["id"]?.stringValue { used.insert(id) }
        }
        for key in ["nodes", "subscriptions", "routes", "dns_profiles", "local_proxies", "rule_sets", "rules", "wireguard_tunnels"] {
            for item in source[key]?.arrayValue ?? [] {
                if let id = item.objectValue?["id"]?.stringValue { used.insert(id) }
            }
        }
        for node in subscriptionNodeItems { used.insert(node.identifier) }
        var candidate = SteerUISpec.generatedID(for: collection)
        while used.contains(candidate) {
            candidate = SteerUISpec.generatedID(for: collection)
        }
        return candidate
    }

    func newDraftItemObject(for key: String) -> [String: JSONValue]? {
        defaultItem(for: key).objectValue
    }

    @discardableResult
    func replaceDraftItem(in key: String, at index: Int, object: [String: JSONValue]) -> Bool {
        if key == "routes", let original = draftItemObject(for: key, at: index) {
            guard !RouteSelector.isManaged(original), !RouteSelector.isManaged(object),
                  selectorProblem(in: object) == nil else { return false }
            if let id = original["id"]?.stringValue, isSelectorMember(id) {
                guard object["id"]?.stringValue == id, object["enabled"]?.boolValue != false,
                      object["kind"]?.stringValue == original["kind"]?.stringValue else { return false }
            }
        }
        if key == "subscriptions", object["mode"]?.stringValue != "policy",
           draftItemObject(for: key, at: index)?["mode"]?.stringValue == "policy",
           deletionReferences(for: key, at: index).contains(where: { $0.field == "members" }) {
            return false
        }
        var replaced = false
        var prunedSubscriptionID: String?
        mutateCollection(key) { values in
            guard values.indices.contains(index), let existing = values[index].objectValue else { return }
            if key == "rules" {
                let replacement = RuleDraftPolicy.replacement(for: existing, proposed: object)
                if RuleDraftPolicy.isDefault(existing) {
                    values.remove(at: index)
                    values.append(.object(replacement))
                } else {
                    values[index] = .object(replacement)
                }
            } else {
                if key == "subscriptions",
                   existing["mode"]?.stringValue == "policy",
                   object["mode"]?.stringValue != "policy",
                   let subID = existing["id"]?.stringValue, !subID.isEmpty {
                    prunedSubscriptionID = subID
                }
                values[index] = .object(object)
            }
            if key == "subscriptions", SubscriptionScope(object).rules, let id = object["id"]?.stringValue {
                SubscriptionScope.selectRuleSource(id, in: &values)
            }
            replaced = true
        }
        if let prunedSubscriptionID {
            prunePolicyObjectsFromDraft(subscriptionID: prunedSubscriptionID)
        } else if key == "routes" || key == "nodes" {
            pruneSelectorAutosInDraft()
        }
        return replaced
    }

    func setDraftItemEnabled(in key: String, at index: Int, enabled: Bool) {
        if key == "routes", let route = draftItemObject(for: key, at: index) {
            guard !RouteSelector.isManaged(route) else { return }
            if !enabled, let id = route["id"]?.stringValue, isSelectorMember(id) { return }
        }
        mutateCollection(key) { values in
            guard values.indices.contains(index), var object = values[index].objectValue else { return }
            if key == "rules", RuleDraftPolicy.isDefault(object) {
                object["enabled"] = .bool(true)
                values[index] = .object(object)
                return
            }
            object["enabled"] = .bool(enabled)
            values[index] = .object(object)
        }
        if key == "routes" || key == "nodes" {
            pruneSelectorAutosInDraft()
        }
    }

    func draftItemEnabled(in key: String, identifiedBy identifier: String) -> Bool? {
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key],
              let object = values.compactMap(\.objectValue).first(where: {
                  $0["id"]?.stringValue == identifier
              }) else { return nil }
        return object["enabled"]?.boolValue ?? true
    }

    func setDraftItemEnabled(in key: String, identifiedBy identifier: String, enabled: Bool) {
        if key == "routes", let route = draftItems(for: key).first(where: { $0.identifier == identifier }) {
            setDraftItemEnabled(in: key, at: route.index, enabled: enabled)
            return
        }
        mutateCollection(key) { values in
            guard let index = values.firstIndex(where: {
                $0.objectValue?["id"]?.stringValue == identifier
            }), var object = values[index].objectValue else { return }
            if key == "rules", RuleDraftPolicy.isDefault(object) {
                object["enabled"] = .bool(true)
            } else {
                object["enabled"] = .bool(enabled)
            }
            values[index] = .object(object)
        }
    }

    func moveDraftItem(in key: String, at index: Int, offset: Int) {
        mutateCollection(key) { values in
            let destination = index + offset
            guard values.indices.contains(index), values.indices.contains(destination) else { return }
            if key == "rules" {
                guard values[index].objectValue.map(RuleDraftPolicy.isDefault) != true,
                      values[destination].objectValue.map(RuleDraftPolicy.isDefault) != true else { return }
            }
            values.swapAt(index, destination)
        }
    }

    @discardableResult
    func moveDraftItem(in key: String, identifiedBy identifier: String, offset: Int, visibleIDs: [String]) -> Bool {
        guard offset == -1 || offset == 1,
              let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key],
              let policy = SteerUISpec.orderingPolicy(for: key) else { return false }
        let idField = policy.stableIDField
        let objects = values.compactMap(\.objectValue)
        guard let source = objects.first(where: { $0[idField]?.stringValue == identifier }),
              SteerUISpec.isMovable(collection: key, object: source) else { return false }
        let peers = visibleIDs.compactMap { visibleID in
            objects.first(where: { $0[idField]?.stringValue == visibleID })
        }.filter {
            SteerUISpec.isMovable(collection: key, object: $0)
        }
        guard let position = peers.firstIndex(where: { $0[idField]?.stringValue == identifier }),
              peers.indices.contains(position + offset),
              let targetID = peers[position + offset][idField]?.stringValue else { return false }
        mutateCollection(key) { collection in
            guard let sourceIndex = collection.firstIndex(where: { $0.objectValue?[idField]?.stringValue == identifier }),
                  var targetIndex = collection.firstIndex(where: { $0.objectValue?[idField]?.stringValue == targetID }) else { return }
            let moved = collection.remove(at: sourceIndex)
            if sourceIndex < targetIndex { targetIndex -= 1 }
            collection.insert(moved, at: offset < 0 ? targetIndex : targetIndex + 1)
        }
        return true
    }

    @discardableResult
    func moveDraftItem(in key: String, identifiedBy identifier: String, before targetIdentifier: String?) -> Bool {
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key],
              let policy = SteerUISpec.orderingPolicy(for: key) else { return false }
        let idField = policy.stableIDField
        let objects = values.compactMap(\.objectValue)
        guard let source = objects.first(where: { $0[idField]?.stringValue == identifier }),
              SteerUISpec.isMovable(collection: key, object: source) else { return false }
        let target = targetIdentifier.flatMap { targetID in
            objects.first(where: { $0[idField]?.stringValue == targetID })
        }
        if let target {
            guard SteerUISpec.isMovable(collection: key, object: target),
                  target[idField]?.stringValue != identifier else { return false }
        }
        mutateCollection(key) { collection in
            guard let sourceIndex = collection.firstIndex(where: { $0.objectValue?[idField]?.stringValue == identifier }) else { return }
            let moved = collection.remove(at: sourceIndex)
            if let targetIdentifier,
               let targetIndex = collection.firstIndex(where: { $0.objectValue?[idField]?.stringValue == targetIdentifier }) {
                collection.insert(moved, at: targetIndex)
                return
            }
            let lastPeer = collection.lastIndex(where: { value in
                guard let object = value.objectValue else { return false }
                return SteerUISpec.isMovable(collection: key, object: object)
            })
            collection.insert(moved, at: lastPeer.map { $0 + 1 } ?? collection.endIndex)
        }
        return true
    }

    @discardableResult
    func appendDraftItem(to key: String, object: [String: JSONValue]) -> Bool {
        if key == "rules", RuleDraftPolicy.isDefault(object) { return false }
        if key == "routes", RouteSelector.isManaged(object) || selectorProblem(in: object) != nil { return false }
        var appended = false
        mutateCollection(key) { values in
            if key == "rules",
               let defaultIndex = values.firstIndex(where: {
                   $0.objectValue.map(RuleDraftPolicy.isDefault) == true
               }) {
                values.insert(.object(object), at: defaultIndex)
            } else {
                values.append(.object(object))
            }
            if key == "subscriptions", SubscriptionScope(object).rules, let id = object["id"]?.stringValue {
                SubscriptionScope.selectRuleSource(id, in: &values)
            }
            appended = true
        }
        return appended
    }

    func removeDraftItem(from key: String, at index: Int) {
        if let reason = deletionBlockReason(for: key, at: index) {
            message = reason
            return
        }
        var removedSubscriptionID: String?
        // Deleting a subscription removes it (and any policy-synced objects it
        // owns) from the draft. Its stored nodes are not part of the draft; the
        // backend deletes them after the next successful save.
        mutateCollection(key) { values in
            guard values.indices.contains(index) else { return }
            if key == "subscriptions" {
                removedSubscriptionID = values[index].objectValue?["id"]?.stringValue
            }
            values.remove(at: index)
        }
        if let removedSubscriptionID, !removedSubscriptionID.isEmpty {
            prunePolicyObjectsFromDraft(subscriptionID: removedSubscriptionID)
        } else if key == "routes" || key == "nodes" {
            pruneSelectorAutosInDraft()
        }
    }

    private func prunePolicyObjectsFromDraft(subscriptionID: String) {
        guard !subscriptionID.isEmpty, var root = parseDraft()?.objectValue else { return }
        var changed = false
        var removedRouteIDs = Set<String>()
        var removedDNSIDs = Set<String>()

        for collection in ["wireguard_tunnels", "rule_sets", "dns_profiles"] {
            guard case let .array(items)? = root[collection] else { continue }
            var filtered: [JSONValue] = []
            for item in items {
                if item.objectValue?["source_subscription"]?.stringValue == subscriptionID {
                    if collection == "dns_profiles", let id = item.objectValue?["id"]?.stringValue, !id.isEmpty {
                        removedDNSIDs.insert(id)
                    }
                    changed = true
                } else {
                    filtered.append(item)
                }
            }
            if filtered.count != items.count {
                root[collection] = .array(filtered)
            }
        }

        if case let .array(routes)? = root["routes"] {
            var updatedRoutes: [JSONValue] = []
            for item in routes {
                guard var obj = item.objectValue else {
                    updatedRoutes.append(item)
                    continue
                }
                let kind = obj["kind"]?.stringValue ?? ""
                if obj["source_subscription"]?.stringValue == subscriptionID {
                    if kind == "direct" || kind == "block" {
                        obj.removeValue(forKey: "source_subscription")
                        updatedRoutes.append(.object(obj))
                    } else if let id = obj["id"]?.stringValue, !id.isEmpty {
                        removedRouteIDs.insert(id)
                    }
                    changed = true
                } else {
                    updatedRoutes.append(item)
                }
            }
            root["routes"] = .array(updatedRoutes)
        }

        let remainingRoutes = (root["routes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let fallbackRouteID = remainingRoutes.first(where: {
            ($0["enabled"]?.boolValue ?? true) && $0["kind"]?.stringValue == "direct"
        })?["id"]?.stringValue
            ?? remainingRoutes.first(where: { $0["enabled"]?.boolValue ?? true })?["id"]?.stringValue
            ?? ""

        var remainingDNS = (root["dns_profiles"]?.arrayValue ?? []).compactMap(\.objectValue)
        let defaultNeedsFallbackDNS = (root["rules"]?.arrayValue ?? []).contains {
            guard let obj = $0.objectValue, obj["default"]?.boolValue == true,
                  let dnsID = obj["dns_profile"]?.stringValue else { return false }
            return removedDNSIDs.contains(dnsID)
        }
        if defaultNeedsFallbackDNS,
           !remainingDNS.contains(where: { $0["enabled"]?.boolValue ?? true }) {
            let bootServer = root["bootstrap"]?.objectValue?["server"]?.stringValue ?? "1.1.1.1"
            let newDNSID = uniqueGeneratedID(for: "dns_profiles", in: root)
            let fallbackObj: [String: JSONValue] = [
                "id": .string(newDNSID),
                "enabled": .bool(true),
                "name": .string("Default DNS"),
                "protocol": .string("udp"),
                "server": .string(bootServer.isEmpty ? "1.1.1.1" : bootServer),
                "server_port": .number(53),
            ]
            var dnsList = root["dns_profiles"]?.arrayValue ?? []
            dnsList.append(.object(fallbackObj))
            root["dns_profiles"] = .array(dnsList)
            remainingDNS.append(fallbackObj)
            changed = true
        }
        let fallbackDNSID = remainingDNS.first(where: { $0["enabled"]?.boolValue ?? true })?["id"]?.stringValue ?? ""

        if case let .array(rules)? = root["rules"] {
            var updatedRules: [JSONValue] = []
            for item in rules {
                guard var obj = item.objectValue else {
                    updatedRules.append(item)
                    continue
                }
                let isDefault = obj["default"]?.boolValue == true
                if !isDefault && obj["source_subscription"]?.stringValue == subscriptionID {
                    changed = true
                    continue
                }
                if isDefault {
                    if obj["source_subscription"]?.stringValue == subscriptionID {
                        obj.removeValue(forKey: "source_subscription")
                        changed = true
                    }
                    if let routeID = obj["route"]?.stringValue, removedRouteIDs.contains(routeID), !fallbackRouteID.isEmpty {
                        obj["route"] = .string(fallbackRouteID)
                        changed = true
                    }
                    if let dnsID = obj["dns_profile"]?.stringValue, removedDNSIDs.contains(dnsID), !fallbackDNSID.isEmpty {
                        obj["dns_profile"] = .string(fallbackDNSID)
                        changed = true
                    }
                }
                updatedRules.append(.object(obj))
            }
            root["rules"] = .array(updatedRules)
        }

        if pruneSelectorAutos(in: &root) {
            changed = true
        }

        if changed {
            writeDraft(.object(root), context: "subscriptions")
        }
    }

    private func pruneSelectorAutosInDraft() {
        guard var root = parseDraft()?.objectValue else { return }
        if pruneSelectorAutos(in: &root) {
            writeDraft(.object(root), context: "routes")
        }
    }

    private func pruneSelectorAutos(in root: inout [String: JSONValue]) -> Bool {
        guard var main = root["main"]?.objectValue,
              let rawAutos = main["selector_autos"]?.arrayValue, !rawAutos.isEmpty else {
            return false
        }
        let routesByID = Dictionary(
            (root["routes"]?.arrayValue ?? []).compactMap { value -> (String, [String: JSONValue])? in
                guard let obj = value.objectValue, let id = obj["id"]?.stringValue, !id.isEmpty else { return nil }
                return (id, obj)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var nodeEnabledByID: [String: Bool] = [:]
        for item in nodeItems {
            nodeEnabledByID[item.identifier] = item.enabled
        }
        for value in root["nodes"]?.arrayValue ?? [] {
            guard let obj = value.objectValue, let id = obj["id"]?.stringValue, !id.isEmpty else { continue }
            nodeEnabledByID[id] = obj["enabled"]?.boolValue ?? true
        }
        var changed = false
        var seen = Set<String>()
        var hasDefault = Set<String>()
        var kept: [JSONValue] = []
        for entry in rawAutos {
            guard var draft = SelectorAutoDraft(entry),
                  seen.insert(draft.policyKey).inserted,
                  let route = routesByID[draft.route],
                  (route["enabled"]?.boolValue ?? true) else {
                changed = true
                continue
            }
            let kind = route["kind"]?.stringValue ?? ""
            var validTargets: [String] = []
            switch kind {
            case "selector":
                guard !draft.udp else {
                    changed = true
                    continue
                }
                validTargets = (route["members"]?.arrayValue ?? []).compactMap(\.stringValue).filter { memberID in
                    guard let child = routesByID[memberID] else { return false }
                    return child["enabled"]?.boolValue ?? true
                }
                guard validTargets.count >= 2 else {
                    changed = true
                    continue
                }
            case "single":
                let pool = draft.udp ? RouteNodePool.udpNodeIDs(in: route) : RouteNodePool.primaryNodeIDs(in: route)
                validTargets = pool.filter { nodeID in
                    if let enabled = nodeEnabledByID[nodeID] { return enabled }
                    return true
                }
                guard validTargets.count >= 2 else {
                    changed = true
                    continue
                }
                validTargets.append(SelectorAutoDraft.urltestTarget)
            default:
                changed = true
                continue
            }
            let targetSet = Set(validTargets)
            if draft.mode == "rules" {
                let validRules = draft.rules.filter { targetSet.contains($0.target) }
                if validRules.count != draft.rules.count {
                    changed = true
                }
                guard !validRules.isEmpty else {
                    changed = true
                    continue
                }
                draft.rules = validRules
            }
            if !targetSet.contains(draft.fallback) {
                let chosen: String
                if kind == "single" {
                    chosen = SelectorAutoDraft.urltestTarget
                } else {
                    chosen = (draft.mode == "rules" ? validTargets.first { $0 != draft.rules.first?.target } : nil) ?? validTargets[0]
                }
                draft.fallback = chosen
                changed = true
            }
            if draft.defaultAuto {
                if hasDefault.contains(draft.statusKey) {
                    draft.defaultAuto = false
                    changed = true
                } else {
                    hasDefault.insert(draft.statusKey)
                }
            }
            kept.append(draft.json)
        }
        guard changed else { return false }
        if kept.isEmpty {
            main.removeValue(forKey: "selector_autos")
        } else {
            main["selector_autos"] = .array(kept)
        }
        root["main"] = .object(main)
        return true
    }

    func deletionBlockReason(for key: String, at index: Int) -> String? {
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key], values.indices.contains(index),
              let object = values[index].objectValue,
              let identifier = object["id"]?.stringValue else { return "项目已不存在" }

        switch key {
        case "routes":
            let kind = object["kind"]?.stringValue ?? ""
            if kind == "direct" || kind == "block" { return "Direct 和 Reject 是系统路由，不能删除" }
            if RouteSelector.isManaged(object) { return "托管出口组由订阅维护，请在「分流与出口」切换出口" }
        case "rules":
            if object["default"]?.boolValue == true { return "Default 规则必须保留" }
        default:
            break
        }
        let references = SteerUISpec.inboundReferences(
            root: referenceRoot(root), targetCollection: key, targetID: identifier
        )
        if !references.isEmpty {
            return "仍被其他配置使用，请先修改相关引用"
        }
        return nil
    }

    func deletionReferences(for key: String, at index: Int) -> [UIObjectReference] {
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key], values.indices.contains(index),
              let identifier = values[index].objectValue?["id"]?.stringValue else { return [] }
        return SteerUISpec.inboundReferences(
            root: referenceRoot(root), targetCollection: key, targetID: identifier
        )
    }

    /// The draft joined with the stored subscription nodes, as the backend sees
    /// the complete Intent. Only used for reference checks; it is never saved.
    private func referenceRoot(_ root: [String: JSONValue]) -> [String: JSONValue] {
        Self.referenceRoot(root, inventory: subscriptionNodeInventory)
    }

    nonisolated static func referenceRoot(
        _ root: [String: JSONValue], inventory: SubscriptionNodeInventory
    ) -> [String: JSONValue] {
        let stored = inventory.subscriptions.flatMap(\.nodes).map { JSONValue.object($0.object) }
        guard !stored.isEmpty else { return root }
        var complete = root
        complete["nodes"] = .array((root["nodes"]?.arrayValue ?? []) + stored)
        return complete
    }

    func moveDraftItem(in key: String, from source: IndexSet, to destination: Int) {
        mutateCollection(key) { values in
            guard key == "rules" else {
                values.move(fromOffsets: source, toOffset: destination)
                return
            }
            let defaultIndex = values.firstIndex {
                $0.objectValue.map(RuleDraftPolicy.isDefault) == true
            }
            guard !source.contains(where: { index in
                values.indices.contains(index) && values[index].objectValue.map(RuleDraftPolicy.isDefault) == true
            }) else { return }
            values.move(fromOffsets: source, toOffset: min(destination, defaultIndex ?? values.endIndex))
        }
    }

    func openDomainDiagnosis(_ input: DomainInput) {
        navigation.openDiagnostics(.domain, input: input)
    }

    func diagnose(_ input: DomainInput, live: Bool) async throws -> DomainReport {
        guard let client = backend as? NEBackendClient, !live || isRunning else {
            throw BackendClientError.processFailed("连接状态已改变，请重试")
        }
        return try await client.diagnose(input, document: live ? nil : rawJSON)
    }

    func inspectConfiguration(loaded: Bool) async throws -> ConfigurationInspection {
        guard let client = backend as? NEBackendClient, !loaded || isRunning else {
            throw BackendClientError.processFailed("配置当前不可用")
        }
        return try await client.inspectConfiguration(document: loaded ? "" : rawJSON, loaded: loaded)
    }

    private func replaceDraft(with snapshot: ConfigurationSnapshot) {
        subscriptionSyncTarget = nil
        rawJSON = snapshot.document
        savedDraftBaseline = snapshot.document
        savedRevision = snapshot.revision
        revisionConflict = nil
        isDirty = false
        validation = nil
        validationFocus = nil
    }

    private func updateComponentStatus(_ components: SystemComponentsStatus) {
        if systemComponentsInstalled != components.installed {
            systemComponentsInstalled = components.installed
        }
        if embeddedInstallerAvailable != components.embeddedInstallerAvailable {
            embeddedInstallerAvailable = components.embeddedInstallerAvailable
        }
        if embeddedUninstallerAvailable != components.embeddedUninstallerAvailable {
            embeddedUninstallerAvailable = components.embeddedUninstallerAvailable
        }
        if systemComponentsUpdateAvailable != components.updateAvailable {
            systemComponentsUpdateAvailable = components.updateAvailable
        }
        if systemComponentsHaveArtifacts != components.hasInstalledArtifacts {
            systemComponentsHaveArtifacts = components.hasInstalledArtifacts
        }
        if systemComponentFacts != components.facts {
            systemComponentFacts = components.facts
        }
    }

    private func installOverviewLifecycle(_ lifecycle: OverviewLifecycleState) {
        refreshNextExits()
        if overviewLifecycle != lifecycle {
            overviewLifecycle = lifecycle
        }
        if runtime != lifecycle.active {
            runtime = lifecycle.active
        }
        switch operationErrorKind {
        case .start:
            if lifecycle.active.healthy { clearOperationError() }
        case .stop:
            if !lifecycle.active.healthy { clearOperationError() }
        case .apply:
            if let apply = lifecycle.active.lastApply,
               apply.result.ok,
               apply.sequence != operationErrorApplySequence {
                clearOperationError()
            }
        case .other:
            break
        }
    }

    private func refreshOverviewLifecycleIfAvailable() async {
        do {
            installOverviewLifecycle(try await backend.overviewState())
        } catch {
            runtime.error = "状态刷新失败：\(error.localizedDescription)"
        }
    }

    var pendingDiffTooltip: String {
        if draftSyntaxError != nil {
            return "当前 JSON 存在语法错误，请修正后再应用"
        }
        if let pendingDiff {
            return pendingDiff.conciseSummary
        }
        return "点击「变更详情」可查看与当前运行配置的差异"
    }

    func schedulePendingDiffRefresh() {
        diffRefreshTask?.cancel()
        guard hasInitializedDraft else { return }
        guard isDirty || (isRunning && overviewLifecycle.pendingApply) else {
            pendingDiff = nil
            pendingDiffError = ""
            return
        }
        guard draftSyntaxError == nil else {
            pendingDiff = nil
            return
        }
        let document = isDirty ? rawJSON : nil
        diffRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.performDiffRefresh(document: document)
        }
    }

    func refreshPendingDiffNow() {
        diffRefreshTask?.cancel()
        guard draftSyntaxError == nil else {
            pendingDiff = nil
            pendingDiffError = "配置存在语法错误，无法生成差异"
            return
        }
        let document = isDirty ? rawJSON : nil
        Task { [weak self] in
            await self?.performDiffRefresh(document: document)
        }
    }

    private func performDiffRefresh(document: String?) async {
        isLoadingDiff = true
        pendingDiffError = ""
        defer { isLoadingDiff = false }
        do {
            if !isRunning, isDirty, let baseline = savedDraftBaseline, !baseline.isEmpty {
                let changes = try await DraftEdits.compare(saved: baseline, current: document ?? rawJSON)
                pendingDiff = IntentDiffPayload(
                    hasActive: false,
                    hasChanges: !changes.isEmpty,
                    willRestart: false,
                    hotSwitchOnly: false,
                    changes: changes
                )
            } else {
                pendingDiff = try await backend.diff(document: document)
            }
        } catch {
            pendingDiffError = error.localizedDescription
        }
    }

    private func draftMatches(document: String, sequence: UInt64) -> Bool {
        draftMutationSequence == sequence && rawJSON == document
    }

    @discardableResult
    private func adoptSavedRevision(
        _ revision: String,
        document: String,
        draftSequence: UInt64
    ) -> Bool {
        let draftStayedAtSavedVersion = draftMatches(document: document, sequence: draftSequence)
        subscriptionSyncTarget = nil
        savedDraftBaseline = document
        savedRevision = revision
        revisionConflict = nil
        isDirty = !draftStayedAtSavedVersion
        return draftStayedAtSavedVersion
    }

    @discardableResult
    private func saveCurrentDraft(
        document: String,
        expectedRevision: String,
        draftSequence: UInt64
    ) async throws -> Bool {
        let outcome = try await backend.save(document: document, expectedRevision: expectedRevision)
        let draftStayedAtSavedVersion = adoptSavedRevision(
            outcome.revision,
            document: document,
            draftSequence: draftSequence
        )
        await refreshOverviewLifecycleIfAvailable()
        await refreshProbeResultsIfAvailable()
        await refreshSubscriptionNodesIfAvailable()
        if let statuses = try? await backend.subscriptionStatuses() { subscriptionRuntime = statuses }
        if draftStayedAtSavedVersion { validation = outcome.validation }
        message = draftStayedAtSavedVersion
            ? "配置已保存；运行配置未改变"
            : "操作开始时的工作副本已保存；期间产生的新修改仍未保存"
        return draftStayedAtSavedVersion
    }

    @discardableResult
    private func applyCurrentDraft(
        document: String,
        expectedRevision: String,
        draftSequence: UInt64
    ) async throws -> Bool {
        let outcome = try await backend.apply(document: document, expectedRevision: expectedRevision)
        runtime = outcome.status
        await refreshOverviewLifecycleIfAvailable()
        await refreshProbeResultsIfAvailable()
        await refreshSubscriptionNodesIfAvailable()
        updateComponentStatus(await backend.componentStatus())
        let persistedDocument = outcome.updatedDocument ?? document
        let draftStayedAtSavedVersion: Bool
        if let updated = outcome.updatedDocument,
           draftMatches(document: document, sequence: draftSequence) {
            replaceDraft(with: ConfigurationSnapshot(document: updated, revision: outcome.revision))
            draftStayedAtSavedVersion = true
        } else {
            draftStayedAtSavedVersion = adoptSavedRevision(
                outcome.revision,
                document: persistedDocument,
                draftSequence: draftSequence
            )
        }
        if draftStayedAtSavedVersion, let writeValidation = outcome.validation {
            validation = writeValidation
        }
        if !outcome.applied {
            let reason = outcome.error.isEmpty ? "运行配置未改变，请查看「连接与诊断 → 网络与日志」。" : outcome.error
            recordOperationError(title: "保存并应用失败", detail: reason, kind: .apply)
            message = draftStayedAtSavedVersion
                ? "配置已保存，但应用失败：\(outcome.error.isEmpty ? "运行配置未改变" : outcome.error)"
                : "操作开始时的工作副本已保存但应用失败；期间产生的新修改仍未保存"
        } else {
            clearOperationError()
            message = draftStayedAtSavedVersion
                ? (runtime.healthy ? "配置已应用，Steer 运行正常" : "配置已保存，Steer 已停用")
                : "操作开始时的工作副本已应用；期间产生的新修改仍未保存"
            appendUnchangedRuntimeNotice(outcome)
        }
        return draftStayedAtSavedVersion
    }

    private func appendUnchangedRuntimeNotice(_ outcome: ApplyOutcome) {
        guard SteerUISpec.showsUnchangedRuntimeNotice(outcome.applyResult) else { return }
        message += "；" + SteerUISpec.unchangedRuntimeNotice
    }

    private func refreshProbeResultsIfAvailable() async {
        if let results = try? await backend.probeResults() {
            installProbeResults(results)
        }
    }

    @discardableResult
    private func recordRevisionConflict(_ error: Error, operation: DraftConflictOperation) -> Bool {
        guard let backendError = error as? BackendClientError,
              case let .revisionConflict(currentRevision) = backendError else { return false }
        revisionConflict = DraftRevisionConflict(currentRevision: currentRevision, operation: operation)
        isDirty = true
        message = "服务器配置已变化；本地工作副本、已保存配置和运行配置均未被此次操作修改"
        return true
    }

    @discardableResult
    private func recordValidationFailure(_ error: Error, document: String, sequence: UInt64) -> Bool {
        guard let backendError = error as? BackendClientError,
              case let .validationFailed(result) = backendError else { return false }
        if draftMatches(document: document, sequence: sequence) {
            validation = result
            validationFocus = nil
            message = "配置校验失败：\(result.errors.count) 个错误，\(result.warnings.count) 个警告；未保存也未应用"
        } else {
            message = "保存时校验失败，但工作副本已变化；旧问题结果已丢弃"
        }
        return true
    }

    private func perform(
        message pendingMessage: String,
        errorTitle: String? = nil,
        errorKind: OperationErrorKind = .other,
        operation: @escaping () async throws -> Void
    ) {
        guard !isBusy, pendingDraftAction == nil else { return }
        isBusy = true
        message = pendingMessage
        Task {
            defer {
                isBusy = false
                if needsFollowUpExternalSync {
                    needsFollowUpExternalSync = false
                    handleExternalVPNStatusChange()
                }
            }
            do {
                try await operation()
            } catch {
                message = error.localizedDescription
                if let errorTitle {
                    recordOperationError(title: errorTitle, detail: error.localizedDescription, kind: errorKind)
                }
            }
        }
    }

    private func parseDraft() -> JSONValue? {
        refreshDraftCache()
        return cachedDraftValue
    }

    private func refreshDraftCache() {
        guard cachedDraftDocument != rawJSON else { return }
        cachedDraftDocument = rawJSON
        cachedRoutingGraph = nil
        cachedDraftItems.removeAll(keepingCapacity: true)
        cachedSubscriptionNodeItems = nil
        cachedNodeItems = nil
        draftDecodeCount += 1
        let data = Data(rawJSON.utf8)
        do {
            cachedDraftValue = try JSONDecoder().decode(JSONValue.self, from: data)
            cachedDraftError = nil
        } catch {
            cachedDraftValue = nil
            cachedDraftError = error.localizedDescription
        }
    }

    private func mutateCollection(_ key: String, _ mutate: (inout [JSONValue]) -> Void) {
        guard pendingDraftAction == nil else { return }
        guard var root = parseDraft()?.objectValue else {
            message = "当前 JSON 配置格式有误，无法修改此项目"
            return
        }
        var values: [JSONValue]
        if case let .array(existing)? = root[key] { values = existing } else { values = [] }
        mutate(&values)
        root[key] = .array(values)
        writeDraft(.object(root), context: key)
    }

    private func writeDraft(_ value: JSONValue, context: String) {
        guard pendingDraftAction == nil else { return }
        do {
            let data = try JSONEncoder.pretty.encode(value)
            rawJSON = String(decoding: data, as: UTF8.self)
            markDirty()
        } catch {
            message = "写回 \(context) 失败：\(error.localizedDescription)"
        }
    }

    private func defaultItem(for key: String) -> JSONValue {
        let id = SteerUISpec.generatedID(for: key)
        let firstNode = nodeItems.first(where: \.enabled)?.identifier ?? ""
        let routes = draftItems(for: "routes")
        let firstRoute = routes.first(where: { $0.enabled && $0.kind == "direct" })?.identifier
            ?? routes.first(where: \.enabled)?.identifier ?? ""
        let firstDNS = draftItems(for: "dns_profiles").first(where: \.enabled)?.identifier ?? ""
        var overrides: [String: JSONValue] = [:]
        switch key {
        case "routes":
            overrides["node"] = .string(firstNode)
        case "rules":
            overrides["dns_profile"] = .string(firstDNS)
            overrides["route"] = .string(firstRoute)
        default: break
        }
        return .object(SteerUISpec.creationObject(for: key, id: id, overrides: overrides))
    }

    private func draftItemDetail(key: String, object: [String: JSONValue]) -> String {
        if let server = object["server"]?.stringValue {
            let port = object["server_port"]?.numberValue.map { String(Int($0)) } ?? ""
            return port.isEmpty ? server : "\(server):\(port)"
        }
        if let listen = object["listen"]?.stringValue {
            let port = object["listen_port"]?.numberValue.map { String(Int($0)) } ?? ""
            return port.isEmpty ? listen : "\(listen):\(port)"
        }
        if key == "subscriptions" || key == "rule_sets" {
            if key == "subscriptions", let token = object["url"]?.stringValue, LocalSourceFile.isLocal(token) {
                return LocalSourceFile.name(token) ?? "请重新选择文件"
            }
            // Keep path tokens, user info and signed queries out of the list and its tooltip.
            let url = URLComponents(string: object["url"]?.stringValue ?? "")?.host ?? "—"
            let detour = object["detour"]?.stringValue ?? ""
            if !detour.isEmpty {
                return "\(url) · 经 \(referencedTitle(key: "routes", identifier: detour))"
            }
            return url
        }
        if let url = object["url"]?.stringValue { return url }
        if key == "wireguard_tunnels" { return "\(object["peers"]?.arrayValue?.count ?? 0) Peers · \(object["access"]?.arrayValue?.count ?? 0) 个本机服务" }
        if key == "routes" {
            let kind = object["kind"]?.stringValue ?? ""
            if let selector = routeSelector(in: object) { return selector.summary }
            if kind == "wireguard" { return referencedTitle(key:"wireguard_tunnels", identifier:object["tunnel"]?.stringValue) }
            if kind == "direct" { return "系统直连" }
            if kind == "block" { return "拒绝连接" }
            let primaryIDs = RouteNodePool.primaryNodeIDs(in: object)
            let udpIDs = RouteNodePool.udpNodeIDs(in: object)
            let detour = referencedTitle(key: "routes", identifier: object["detour"]?.stringValue)
            let primary: String
            if primaryIDs.isEmpty {
                primary = "未选择节点"
            } else {
                let first = referencedTitle(key: "nodes", identifier: primaryIDs[0])
                primary = primaryIDs.count == 1 ? first : "\(first) +\(primaryIDs.count - 1)"
            }
            var summary = detour.isEmpty ? primary : "\(detour) → \(primary)"
            if !udpIDs.isEmpty {
                let firstUDP = referencedTitle(key: "nodes", identifier: udpIDs[0])
                let udpSummary = udpIDs.count == 1 ? firstUDP : "\(firstUDP) +\(udpIDs.count - 1)"
                summary += " · UDP \(udpSummary)"
            }
            return summary
        }
        if key == "rules" {
            let labels = [
                "allowed_ips":"出口 AllowedIPs", "rule_set": "规则集", "inbound": "本地入口", "domain_match": "域名", "ip_match": "目标 IP",
                "source_ip_cidr": "源 IP", "source_mac_address": "源 MAC",
                "network": "网络", "protocol": "协议", "port": "端口", "port_range": "端口范围",
            ]
            var summary = SteerUISpec.ruleSummaryTokens(object).map { token -> String in
                if token == "default" { return "Default" }
                let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
                let field = parts[0]
                let label = labels[field] ?? field
                if ["rule_set", "domain_match", "ip_match", "source_ip_cidr"].contains(field),
                   let values = object[field]?.arrayValue, !values.isEmpty {
                    let sample = values.prefix(2).compactMap { value -> String? in
                        guard let raw = value.stringValue else { return nil }
                        return field == "rule_set" ? referencedTitle(key: "rule_sets", identifier: raw) : raw
                    }
                    if !sample.isEmpty {
                        let more = values.count > 2 ? " 等 \(values.count) 项" : ""
                        return label + " " + sample.joined(separator: "、") + more
                    }
                }
                return "\(label) \(parts.count > 1 ? parts[1] : "")"
            }
            if summary.isEmpty { summary = ["无匹配条件"] }
            if let route = object["route"]?.stringValue, !route.isEmpty {
                summary.append("路由 \(referencedTitle(key: "routes", identifier: route))")
            }
            if SteerUISpec.ruleDNSContinues(object) {
                summary.append("DNS 由后续规则决定")
            } else if let dns = object["dns_profile"]?.stringValue, !dns.isEmpty {
                summary.append("DNS \(referencedTitle(key: "dns_profiles", identifier: dns))")
            }
            return summary.joined(separator: " · ")
        }
        let route = object["route"]?.stringValue
        let dns = object["dns_profile"]?.stringValue
        var details: [String] = []
        if let route, !route.isEmpty {
            details.append("路由 \(referencedTitle(key: "routes", identifier: route))")
        }
        if let dns, !dns.isEmpty {
            details.append("DNS \(referencedTitle(key: "dns_profiles", identifier: dns))")
        }
        return details.isEmpty ? "待配置" : details.joined(separator: " · ")
    }

    private func referencedTitle(key: String, identifier: String?) -> String {
        guard let identifier, !identifier.isEmpty else { return "" }
        guard let root = parseDraft()?.objectValue,
              case let .array(values)? = root[key],
              let object = values.compactMap(\.objectValue).first(where: {
                  $0["id"]?.stringValue == identifier
              }) else {
            if key == "nodes", let node = subscriptionNodeItems.first(where: { $0.identifier == identifier }) {
                return node.title
            }
            return "未命名项目"
        }
        let name = object["name"]?.stringValue ?? ""
        if !name.isEmpty { return name }
        let kind = object["type"]?.stringValue
            ?? object["kind"]?.stringValue
            ?? object["protocol"]?.stringValue
            ?? (object["default"]?.boolValue == true ? "default" : "")
        return draftItemFallbackTitle(key: key, kind: kind)
    }

    private func draftItemFallbackTitle(key: String, kind: String) -> String {
        if key == "routes" {
            if kind == "direct" { return "Direct" }
            if kind == "block" { return "Reject" }
            if kind == "selector" { return "未命名出口组" }
            return "未命名路由"
        }
        if key == "rules", kind == "default" { return "Default" }
        switch key {
        case "nodes": return "未命名节点"
        case "wireguard_tunnels": return "未命名隧道"
        case "dns_profiles": return "未命名 DNS Profile"
        case "local_proxies": return "未命名本地代理"
        case "rule_sets": return "未命名规则集"
        case "rules": return "未命名规则"
        case "subscriptions": return "未命名来源"
        default: return "未命名项目"
        }
    }
}

/// One live control per route and transport, even when several rules point to it.
struct RuleOutlet: Identifiable {
    var id: String { selector.group }
    let title: String
    let rules: [String]
    let selector: RouteSelector
    let defaultTag: String?
    let defaultLabel: String
    let enabled: Bool
}

struct RouteSelector {
    static func isManaged(_ route: [String: JSONValue]) -> Bool {
        route["kind"]?.stringValue == "selector" && !(route["source_subscription"]?.stringValue ?? "").isEmpty
    }

    struct Member {
        let tag: String
        let label: String
        let enabled: Bool
        var isVirtual: Bool = false
    }

    let group: String
    let members: [Member]
    var hasSmartSwitch: Bool = false
    var smartDefault: Bool = false

    // Keep compiler order. Reordering the menu for the default breaks live matching.
    static func nodePool(group: String, ids: [String], nodes: [String: DraftItem], smartAutos: [SelectorAutoDraft] = []) -> RouteSelector {
        let byName = Dictionary(grouping: ids, by: { nodes[$0]?.title ?? $0 })
        var members = ids.map { id -> Member in
            let node = nodes[id]
            let name = node?.title ?? id
            let duplicate = (byName[name]?.count ?? 0) > 1 || name == "自动选优" || name == "智能切换"
            let label = duplicate ? "\(name) · \(id)" : name
            return .init(tag: "\(group)-node-\(id)", label: label, enabled: node?.enabled == true)
        }
        members.append(.init(tag: "\(group)-auto", label: "自动选优", enabled: true, isVirtual: true))
        for auto in smartAutos {
            members.append(.init(tag: auto.compiledTag, label: auto.strategyLabel, enabled: true, isVirtual: true))
        }
        return RouteSelector(
            group: group,
            members: members,
            hasSmartSwitch: !smartAutos.isEmpty,
            smartDefault: smartAutos.contains(where: \.defaultAuto)
        )
    }

    var memberProblem: String? {
        let concrete = members.filter { !$0.isVirtual }
        guard concrete.count >= 2 else { return "请至少添加两个出口" }
        guard Set(concrete.map(\.tag)).count == concrete.count else { return "出口不能重复" }
        guard concrete.allSatisfy(\.enabled) else { return "请选择已启用且没有独立 UDP 节点的直连、WireGuard 或代理路由" }
        return nil
    }

    var summary: String {
        let concrete = members.filter { !$0.isVirtual }
        guard !concrete.isEmpty else { return "未配置出口" }
        let base = concrete.enumerated().map { index, member in
            member.label + (index == 0 && !smartDefault ? "（默认）" : "") + (member.enabled ? "" : "（不可用）")
        }.joined(separator: " / ")
        return hasSmartSwitch ? base + " · 智能切换" : base
    }
}

struct DraftItem: Identifiable, Equatable {
    let id: String
    let index: Int
    let identifier: String
    let title: String
    let kind: String
    let detail: String
    let enabled: Bool
    let subscriptionOwned: Bool
    let sourceSubscription: String?
    let pinnedStale: Bool
    var serverIP: String? = nil
    var nodeDomain: String? = nil
}

private extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}
