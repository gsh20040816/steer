// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Network

private struct FlowPrefix {
    let bytes: [UInt8]
    let length: Int

    init?(_ literal: String) {
        let parts = literal.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              let data = IPv4Address(String(parts[0]))?.rawValue ?? IPv6Address(String(parts[0]))?.rawValue,
              let n = parts.count == 2 ? Int(parts[1]) : data.count * 8,
              (0...data.count * 8).contains(n) else { return nil }
        bytes = Array(data)
        length = n
    }

    func overlaps(_ other: Self) -> Bool {
        guard bytes.count == other.bytes.count else { return false }
        let bits = min(length, other.length)
        for i in 0..<(bits / 8) where bytes[i] != other.bytes[i] { return false }
        let rem = bits % 8
        return rem == 0 || (bytes[bits / 8] ^ other.bytes[bits / 8]) >> (8 - rem) == 0
    }
}

struct TunnelTestSite: Identifiable {
    let id: String
    let routeID: String
    let name: String
    let suggested: String
    let allowed: [String]

    func probe(download: Bool, settings: [String: String]) -> TunnelProbe {
        let fallback = download ? "" : suggested
        let target = settings[id + (download ? ":download" : ":connect")] ?? fallback
        return TunnelProbe(routeID: routeID, tunnelID: id, target: target, download: download)
    }

    func accepts(_ value: String, download: Bool) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 2048,
              !value.contains(where: { $0.isWhitespace || "?#\\".contains($0) }),
              let u = URLComponents(string: value), u.scheme == "https",
              let host = u.host, !host.isEmpty, u.user == nil, u.password == nil, u.url != nil,
              !download || (u.path != "" && u.path != "/") else { return false }
        if let ip = FlowPrefix(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) {
            return allowed.compactMap(FlowPrefix.init).contains { $0.overlaps(ip) }
        }
        return true
    }

    static func suggest(subscription: [String: JSONValue], domains: [String], allowed: [String]) -> String {
        let prefixes = allowed.compactMap(FlowPrefix.init)
        // Never reuse a feed URL, its path, userinfo, token, or query.
        if let raw = subscription["url"]?.stringValue, let url = URLComponents(string: raw),
           url.scheme == "https", let host = url.host,
           let records = subscription["dns_hosts"]?.objectValue?[host]?.arrayValue, !records.isEmpty,
           records.allSatisfy({ entry in
               guard let ip = entry.stringValue.flatMap(FlowPrefix.init) else { return false }
               return prefixes.contains { $0.overlaps(ip) }
           }) {
            var origin = URLComponents()
            origin.scheme = "https"
            origin.host = host
            origin.port = url.port
            origin.path = "/"
            return origin.string ?? ""
        }
        let candidates = domains.filter { $0.hasPrefix("full:") } + domains.filter { $0.hasPrefix("domain:") }
        for domain in candidates {
            let host = String(domain.dropFirst(domain.hasPrefix("full:") ? 5 : 7))
            guard host.contains("."), host.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) }) else { continue }
            return "https://\(host)/"
        }
        return ""
    }
}

/// The order of tests comes from the intent, never from grouping by destination.
/// The right hand side is shared: selectors, UDP pools and fixed exits each appear once.
struct RoutingGraph {
    enum Focus: Hashable {
        case rule(String)
        case group(String)
    }

    struct Step: Identifiable {
        let id: String
        let members: [DraftItem]
        var index: Int { members[0].index }
        let title: String
        let summary: String
        let detail: String
        let source: String
        let isDefault: Bool
        let groups: [String]
    }

    struct Strategy: Identifiable, Equatable {
        enum Kind: Equatable {
            case fixed
            case urltest
            case smart(policyID: String, policyKey: String, autoTag: String, mode: String)
        }
        let id: String
        let title: String
        let kind: Kind
        let targetTag: String?
    }

    struct Choice: Identifiable {
        let id: String
        let title: String
        let enabled: Bool
        let nodeID: String?
        let child: String?
        let automatic: Bool
        var smartSwitch: Bool = false
        var smartPolicyID: String? = nil
        var smartPolicyKey: String? = nil
        let site: TunnelTestSite?
        var serverIP: String? = nil
        var nodeDomain: String? = nil
        var targetKind: String? = nil
        var targetSource: String? = nil
        var tunnel: Bool { site != nil }
        var isVirtual: Bool { automatic || smartSwitch }
    }

    struct Group: Identifiable {
        let id: String
        let title: String
        let selector: RouteSelector?
        let defaultTag: String?
        let enabled: Bool
        let choices: [Choice]
        let ruleIDs: [String]
        let blocked: Bool
        let pinKey: OverviewPin.Key
        var smartSwitchEligible: Bool = false
        var strategies: [Strategy] = []

        var concreteChoices: [Choice] {
            choices.filter { !$0.isVirtual }
        }

        var probeTags: [String] {
            guard enabled, !blocked else { return [] }
            return choices.filter { $0.enabled && !$0.isVirtual }.map(\.id)
        }

        // Node probes use the saved node itself. Never infer node IDs from display
        // names or by splitting compiler tags (both IDs can contain "-node-").
        var nodeIDs: [String] {
            guard enabled else { return [] }
            var seen = Set<String>()
            return choices.filter(\.enabled).compactMap(\.nodeID).filter { seen.insert($0).inserted }
        }

        func activeStrategyID(selected: String?) -> String? {
            guard let selected else { return nil }
            if let matched = strategies.first(where: { $0.targetTag == selected }) {
                return matched.id
            }
            return "fixed"
        }

        @MainActor
        func resolvedConcreteID(selected: String?, model: AppModel, monitor: TelemetryMonitor, live: Bool) -> String? {
            let concrete = concreteChoices
            guard let selected else { return nil }
            if concrete.contains(where: { $0.id == selected }) {
                return selected
            }
            guard let choice = choices.first(where: { $0.id == selected }) else { return nil }
            if choice.automatic {
                guard live, let now = monitor.proxies[choice.id]?.now,
                      concrete.contains(where: { $0.id == now }) else { return nil }
                return now
            }
            if choice.smartSwitch {
                if live {
                    let status = monitor.smartSwitches.values.first { $0.autoTag == choice.id }
                    let firstHop = monitor.proxies[choice.id]?.now ?? status?.targetTag
                    if let firstHop {
                        if firstHop == id + "-auto" {
                            if let secondHop = monitor.proxies[firstHop]?.now,
                               concrete.contains(where: { $0.id == secondHop }) {
                                return secondHop
                            }
                            return nil
                        }
                        if concrete.contains(where: { $0.id == firstHop }) {
                            return firstHop
                        }
                    }
                    return nil
                }
                let draft = model.selectorAutos(for: pinKey.route, udp: pinKey.udp).first { $0.compiledTag == choice.id }
                guard let fallback = draft?.fallback, !fallback.isEmpty, fallback != SelectorAutoDraft.urltestTarget else {
                    return nil
                }
                let directTag = "steer-route-\(fallback)"
                if concrete.contains(where: { $0.id == directTag }) { return directTag }
                let memberTag = "\(id)-node-\(fallback)"
                if concrete.contains(where: { $0.id == memberTag }) { return memberTag }
                return nil
            }
            return nil
        }

        func visibleChoices(expanded: Bool, selected: String?) -> [Choice] {
            guard !expanded, choices.count > 5 else { return choices }
            let keep = choices.filter { $0.isVirtual || $0.id == selected }
            var remaining = max(0, 4 - keep.count)
            return choices.filter { value in
                if value.isVirtual || value.id == selected { return true }
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
        }

        func visibleConcreteChoices(expanded: Bool, resolvedID: String?) -> [Choice] {
            let concrete = concreteChoices
            guard !expanded, concrete.count > 5 else { return concrete }
            let keepResolved = resolvedID.flatMap { rid in concrete.contains { $0.id == rid } ? rid : nil }
            var remaining = keepResolved == nil ? 5 : 4
            return concrete.filter { value in
                if value.id == keepResolved { return true }
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
        }
    }

    let steps: [Step]
    let groups: [Group]
    let inactiveCount: Int

    // Only move an IP-only predicate across provably disjoint IP predicates.
    // A domain may resolve to any address, so it is never crossed.
    private struct Bucket {
        var items: [DraftItem]
        let route: String
        let source: String
        let dns: String
        var domains: [String]
        var ranges: [FlowPrefix]
        var sets: Int
        let eligible: Bool
    }

    private static func compact(_ ordered: [DraftItem], routes: [String: DraftItem],
                                objects: [Int: [String: JSONValue]]) -> [Bucket] {
        var output: [Bucket] = []
        for item in ordered {
            let obj = objects[item.index] ?? [:]
            let target = obj["route"]?.stringValue ?? ""
            let fields = SteerUISpec.contract.ruleMatchFields.filter {
                obj[$0]?.boolValue == true || obj[$0]?.arrayValue?.isEmpty == false
            }
            let source = item.sourceSubscription ?? ""
            let dns = obj["dns_profile"]?.stringValue ?? ""
            let domains = (obj["domain_match"]?.arrayValue ?? []).compactMap(\.stringValue)
            let ips = obj["ip_match"]?.arrayValue ?? []
            let ranges = ips.compactMap { $0.stringValue.flatMap(FlowPrefix.init) }
            let ipSets = ips.filter { $0.stringValue?.hasPrefix("geoip:") == true }.count
            let namedSets = (obj["rule_set"]?.arrayValue ?? []).count
            let sets = ipSets + namedSets
            let eligible = item.kind != "default" && !source.isEmpty && routes[target]?.enabled == true
                && fields.count == 1 && (!domains.isEmpty || namedSets > 0 ||
                    (!ips.isEmpty && ranges.count + ipSets == ips.count))
            var merged = false
            if eligible {
                for i in output.indices.reversed() {
                    let prior = output[i]
                    guard prior.eligible, prior.source == source, prior.dns == dns else { break }
                    if prior.route == target {
                        output[i].items.append(item)
                        output[i].domains += domains
                        output[i].ranges += ranges
                        output[i].sets += sets
                        merged = true
                        break
                    }
                    guard sets == 0, prior.sets == 0, domains.isEmpty, prior.domains.isEmpty,
                          routes[target]?.kind == "wireguard", routes[prior.route]?.kind == "wireguard",
                          !ranges.contains(where: { prior.ranges.contains(where: $0.overlaps) }) else { break }
                }
            }
            if !merged {
                output.append(Bucket(items: [item], route: target, source: source, dns: dns,
                                     domains: domains, ranges: ranges, sets: sets, eligible: eligible))
            }
        }
        return output
    }

    // The same exit can serve many rules. Only a final match identifies a
    // specific rule here. For other connections point at the confirmed exit.
    func connectionFocus(rule: String, payload: String, chains: [String]) -> Focus? {
        let text = [rule, payload].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if ["final", "default"].contains(text.lowercased()), let last = steps.last, last.isDefault,
           last.groups.contains(where: chains.contains) {
            return .rule(last.id)
        }
        let matches = groups.filter { chains.contains($0.id) }
        if matches.count == 1 { return .group(matches[0].id) }
        if let route = matches.first(where: { text.hasSuffix("=> route(\($0.id))") }) {
            return .group(route.id)
        }
        return nil
    }

    func resolved(_ focus: Focus?) -> Focus? {
        switch focus {
        case .rule(let id) where steps.contains(where: { $0.id == id }): return focus
        case .group(let id) where groups.contains(where: { $0.id == id }): return focus
        default:
            let first = steps.first { step in
                groups.contains { $0.selector != nil && step.groups.contains($0.id) }
            } ?? steps.first
            return first.map { .rule($0.id) }
        }
    }

    private static let fields = [
        "rule_set": "规则集", "domain_match": "域名", "ip_match": "目标 IP", "inbound": "入口",
        "source_ip_cidr": "源 IP", "source_mac_address": "源 MAC", "network": "网络",
        "protocol": "协议", "port": "端口", "port_range": "端口范围", "allowed_ips": "隧道网段"
    ]

    static func conditions(_ object: [String: JSONValue]) -> [String] {
        SteerUISpec.contract.ruleMatchFields.compactMap { field in
            if field == "allowed_ips", object[field]?.boolValue == true { return "匹配隧道允许的网段" }
            let values = (object[field]?.arrayValue ?? []).compactMap { value -> String? in
                if let number = value.numberValue { return NSNumber(value: number).stringValue }
                return value.stringValue
            }
            guard !values.isEmpty else { return nil }
            return (fields[field] ?? field) + "  " + values.joined(separator: "、")
        }
    }

    @MainActor
    init(model: AppModel) {
        let routes = Dictionary(model.draftItems(for: "routes").map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        let nodes = Dictionary(model.nodeItems.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        let controls = Dictionary(model.ruleOutlets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rules = model.draftItems(for: "rules")
        let enabled = rules.filter(\.enabled)
        inactiveCount = rules.count - enabled.count
        let sources = Dictionary(model.draftItems(for: "subscriptions").map { ($0.identifier, $0.title) }, uniquingKeysWith: { first, _ in first })
        let objects = routes.mapValues { model.draftItemObject(for: "routes", at: $0.index) ?? [:] }
        var references: [String: [String]] = [:]
        var specs: [(tag: String, route: String, udp: Bool)] = []
        func reference(_ id: String, rule: String, udp: Bool = false) -> String {
            let tag = "steer-route-" + id + (udp ? "-udp" : "")
            if references[tag] == nil { specs.append((tag, id, udp)) }
            references[tag, default: []].append(rule)
            return tag
        }
        let ordered = enabled.filter { $0.kind != "default" } + enabled.filter { $0.kind == "default" }
        let matches = Dictionary(uniqueKeysWithValues: ordered.map {
            ($0.index, model.draftItemObject(for: "rules", at: $0.index) ?? [:])
        })
        let buckets = Self.compact(ordered, routes: routes, objects: matches)
        let subscriptions = model.draftItems(for: "subscriptions")
        var sites: [String: TunnelTestSite] = [:]
        for (id, route) in routes where route.kind == "wireguard" {
            guard let tunnelID = objects[id]?["tunnel"]?.stringValue, !tunnelID.isEmpty else { continue }
            let subscription = subscriptions.first { $0.identifier == route.sourceSubscription }
                .flatMap { model.draftItemObject(for: "subscriptions", at: $0.index) } ?? [:]
            let allowed = model.wireGuardAllowedIPs(routeID: id)
            let domains = buckets.filter { $0.route == id }.flatMap(\.domains)
            let suggested = TunnelTestSite.suggest(subscription: subscription, domains: domains, allowed: allowed)
            sites[id] = TunnelTestSite(id: tunnelID, routeID: id, name: route.title, suggested: suggested, allowed: allowed)
        }
        steps = buckets.map { bucket in
            let item = bucket.items[0]
            let object = matches[item.index] ?? [:]
            let target = object["route"]?.stringValue ?? ""
            let route = objects[target] ?? [:]
            let key = item.id + ":\(item.index)"
            let networks = (object["network"]?.arrayValue ?? []).compactMap(\.stringValue)
            let udp = !RouteNodePool.udpNodeIDs(in: route).isEmpty && (networks.isEmpty || networks.contains("udp"))
            var targets = udp && networks == ["udp"] ? [] : [reference(target, rule: key)]
            if udp {
                targets.append(reference(target, rule: key, udp: true))
            }
            if routes[target]?.kind == "selector" {
                for member in (route["members"]?.arrayValue ?? []).compactMap(\.stringValue)
                where RouteNodePool.primaryNodeIDs(in: objects[member] ?? [:]).count > 1 {
                    _ = reference(member, rule: key)
                }
            }
            if bucket.items.count > 1 {
                var parts: [String] = []
                let sites = bucket.domains.filter { $0.hasPrefix("geosite:") }.count
                let domains = bucket.domains.count - sites
                if domains > 0 { parts.append("域名 \(domains)") }
                if !bucket.ranges.isEmpty { parts.append("网段 \(bucket.ranges.count)") }
                if bucket.sets + sites > 0 { parts.append("规则集 \(bucket.sets + sites)") }
                let order = bucket.items.map { String($0.index + 1) }.joined(separator: "、")
                let name = routes[target]?.title ?? item.title
                let title = routes[target]?.kind == "direct" && name == "Direct" ? "直连" : name
                return Step(id: key, members: bucket.items, title: title,
                            summary: parts.joined(separator: " · "), detail: "原规则 \(order) · 任一命中",
                            source: sources[bucket.source] ?? "订阅已移除", isDefault: false, groups: targets)
            }
            let summary = SteerUISpec.ruleSummaryTokens(object).map { token -> String in
                let split = token.split(separator: ":", maxSplits: 1)
                let field = String(split[0])
                let label = Self.fields[field] ?? field
                return split.count == 2 && field != "allowed_ips" ? "\(label) \(split[1])" : label
            }.joined(separator: " · ")
            let last = item.kind == "default"
            return Step(id: key, members: bucket.items, title: last && item.title == "Default" ? "其他流量" : item.title,
                        summary: last ? "默认出口" : (summary.isEmpty ? "无匹配条件" : summary),
                        detail: item.detail, source: item.sourceSubscription.map { sources[$0] ?? "订阅已移除" } ?? "本地",
                        isDefault: last, groups: targets)
        }

        let prioritized = steps.count <= 6 ? specs :
            specs.filter { controls[$0.tag] != nil } + specs.filter { controls[$0.tag] == nil }
        let ruleKeys = Dictionary(steps.map { step in
            (step.id, step.members.map { $0.id + ":\($0.index)" })
        }, uniquingKeysWith: { first, _ in first })
        groups = prioritized.map { tag, routeID, udp in
            let route = routes[routeID]
            let object = objects[routeID] ?? [:]
            let ids = udp ? RouteNodePool.udpNodeIDs(in: object) : RouteNodePool.primaryNodeIDs(in: object)
            let pinKey = OverviewPin.Key(subscription: route?.sourceSubscription, route: routeID, udp: udp)
            let refs = (references[tag] ?? []).flatMap { key in ruleKeys[key] ?? [key] }
            if let outlet = controls[tag] {
                let mixed = route?.kind == "selector"
                let members = (object["members"]?.arrayValue ?? []).compactMap(\.stringValue)
                var seenSmartTags = Set<String>()
                let smartList = model.selectorAutos(for: routeID, udp: udp).filter {
                    seenSmartTags.insert($0.compiledTag).inserted
                }
                let smartByTag = Dictionary(smartList.map { ($0.compiledTag, $0) }, uniquingKeysWith: { first, _ in first })
                let choices = outlet.selector.members.enumerated().map { index, member -> Choice in
                    let isURLTest = member.tag == tag + "-auto"
                    let smartPolicy = smartByTag[member.tag]
                    let isSmart = smartPolicy != nil || member.tag == tag + "-smart" || member.tag.hasPrefix(tag + "-smart-")
                    let virtual = isURLTest || isSmart
                    let childID = mixed && !virtual && members.indices.contains(index) ? members[index] : nil
                    let childNodes = childID.map { RouteNodePool.primaryNodeIDs(in: objects[$0] ?? [:]) } ?? []
                    let nodeID = mixed ? (childNodes.count == 1 ? childNodes.first : nil) : (!virtual && ids.indices.contains(index) ? ids[index] : nil)
                    let nodeItem = nodeID.flatMap { nodes[$0] }
                    let target = mixed ? childID.flatMap { routes[$0] } : nodeItem
                    let targetKind = isSmart ? "smart" : (isURLTest ? "auto" : (mixed ? target?.kind : "node"))
                    return Choice(id: member.tag, title: member.label, enabled: member.enabled,
                                  nodeID: nodeID, child: childNodes.count > 1 ? member.tag : nil,
                                  automatic: isURLTest, smartSwitch: isSmart,
                                  smartPolicyID: smartPolicy?.id, smartPolicyKey: smartPolicy?.policyKey,
                                  site: childID.flatMap { sites[$0] },
                                  serverIP: nodeItem?.serverIP,
                                  nodeDomain: nodeItem?.nodeDomain,
                                  targetKind: targetKind,
                                  targetSource: virtual ? nil : target?.sourceSubscription)
                }
                var strategies: [Strategy] = [
                    Strategy(id: "fixed", title: "固定选择", kind: .fixed, targetTag: nil)
                ]
                if let autoChoice = choices.first(where: { $0.automatic }) {
                    strategies.append(Strategy(id: autoChoice.id, title: autoChoice.title, kind: .urltest, targetTag: autoChoice.id))
                }
                for policy in smartList {
                    strategies.append(Strategy(
                        id: policy.compiledTag,
                        title: policy.strategyLabel,
                        kind: .smart(policyID: policy.id, policyKey: policy.policyKey, autoTag: policy.compiledTag, mode: policy.mode),
                        targetTag: policy.compiledTag
                    ))
                }
                return Group(id: tag, title: outlet.title, selector: outlet.selector, defaultTag: outlet.defaultTag,
                             enabled: outlet.enabled && outlet.selector.memberProblem == nil,
                             choices: choices, ruleIDs: refs, blocked: false, pinKey: pinKey,
                             smartSwitchEligible: true, strategies: strategies)
            }
            let title: String
            let node = ids.first.flatMap { nodes[$0] }
            switch route?.kind {
            case "direct": title = "直连"
            case "block": title = "拒绝连接"
            case "wireguard": title = "WireGuard · " + (route?.detail ?? "")
            case "single": title = node?.title ?? "节点不可用"
            default: title = "出口不可用"
            }
            let usable = route?.enabled == true && (route?.kind != "single" || node?.enabled == true)
            let choice = Choice(id: tag, title: title, enabled: usable, nodeID: node?.identifier, child: nil,
                                automatic: false, site: sites[routeID],
                                serverIP: node?.serverIP, nodeDomain: node?.nodeDomain)
            let name = route.map { $0.title + (udp ? " · UDP" : "") } ?? "未找到出口"
            return Group(id: tag, title: route?.kind == "direct" && name == "Direct" ? "直连" : name, selector: nil, defaultTag: tag, enabled: usable,
                         choices: [choice], ruleIDs: refs, blocked: route?.kind == "block", pinKey: pinKey)
        }
    }
}

/// Named anchors keep the drawing aligned as the user expands nodes or scrolls either column.
private enum FlowAnchor: Hashable {
    case rule(String)
    case group(String)
    case strategy(String, String)
    case choice(String, String)
}

private struct FlowFrames: PreferenceKey {
    static let defaultValue: [FlowAnchor: Anchor<CGRect>] = [:]
    static func reduce(value: inout [FlowAnchor: Anchor<CGRect>], nextValue: () -> [FlowAnchor: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, last in last })
    }
}

private struct FlowChoiceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

private struct FlowHoverSurface<Content: View>: View {
    @State private var hovering = false
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(hovering)
            .onHover { hovering = $0 }
    }
}

private extension View {
    func flowAnchor(_ key: FlowAnchor) -> some View {
        anchorPreference(key: FlowFrames.self, value: .bounds) { [key: $0] }
    }

    func flowEntityCard(selected: Bool, cornerRadius: CGFloat = 10) -> some View {
        background(Color(nsColor: .controlBackgroundColor),
                   in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor),
                              lineWidth: selected ? 1.25 : 0.75))
    }

    func flowGroupedContainer() -> some View {
        background(Color(nsColor: .controlBackgroundColor),
                   in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.75))
    }

    func flowRowHighlight(selected: Bool, focused: Bool) -> some View {
        background(
            selected ? Color.accentColor.opacity(focused ? 0.12 : 0.06) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }
}

private struct TunnelTestEditor: View {
    let site: TunnelTestSite
    let model: AppModel
    @Binding var settings: [String: String]
    @Environment(\.dismiss) private var dismiss
    @State private var connection: String
    @State private var file: String
    static let key = "wireguard.testTargets"

    init(site: TunnelTestSite, model: AppModel, settings: Binding<[String: String]>) {
        self.site = site
        self.model = model
        _settings = settings
        _connection = State(initialValue: settings.wrappedValue[site.id + ":connect"] ?? "")
        _file = State(initialValue: settings.wrappedValue[site.id + ":download"] ?? "")
    }

    private func valid(_ value: String, download: Bool) -> Bool {
        if value.isEmpty { return true }
        guard site.accepts(value, download: download), let url = URLComponents(string: value) else { return false }
        return !model.draftItems(for: "subscriptions").contains { sub in
            guard let raw = model.draftItemObject(for: "subscriptions", at: sub.index)?["url"]?.stringValue,
                  let feed = URLComponents(string: raw) else { return false }
            return url.host?.lowercased() == feed.host?.lowercased() && url.path == feed.path
        }
    }

    var body: some View {
        let correct = valid(connection, download: false) && valid(file, download: true)
        VStack(alignment: .leading, spacing: 14) {
            Text("测速目标 · " + site.name).font(.headline)
            Text("只使用已连接的 WireGuard 隧道。请选择允许网段内的 HTTPS 服务，地址仅保存在这台 Mac。")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("测连接")
                    TextField(site.suggested.isEmpty ? "https://主机/" : site.suggested, text: $connection)
                }
                GridRow {
                    Text("测下载")
                    TextField("https://主机/测试文件", text: $file)
                }
            }
            Text("连接测到收到响应头为止。下载需使用至少 64 KiB 的文件直链，每次最多读取 4 MiB。请勿填写订阅链接或带密码、令牌的地址。")
                .font(.callout).foregroundStyle(.secondary)
            if !correct {
                Text("请检查 HTTPS 地址、网段和文件路径，去掉账号、参数和片段。").foregroundStyle(.red)
            }
            HStack {
                Button("恢复默认") { connection = ""; file = "" }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    var updated = settings
                    updated[site.id + ":connect"] = connection.isEmpty ? nil : connection
                    updated[site.id + ":download"] = file.isEmpty ? nil : file
                    UserDefaults.standard.set(updated, forKey: Self.key)
                    settings = updated
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!correct)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(22).frame(width: 490)
    }
}

// Local UI preferences are independent of both subscription content and the
// live choice. Never bind a pin by name, array position or a parsed route tag.
struct OverviewPin: Codable, Identifiable, Equatable {
    struct Key: Hashable, Codable {
        let subscription: String?
        let route: String
        let udp: Bool
    }
    let id: Key
    let label: String
}

@MainActor
final class OverviewPins: ObservableObject {
    static let shared = OverviewPins()
    static let defaultsKey = "steer.overview.pins.v1"
    private let defaults: UserDefaults
    @Published private(set) var items: [OverviewPin]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([OverviewPin].self, from: $0) } ?? []
        var seen = Set<OverviewPin.Key>()
        items = stored.filter { !$0.id.route.isEmpty && seen.insert($0.id).inserted }
    }

    private func persist(_ list: [OverviewPin]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
        items = list
    }

    func contains(_ key: OverviewPin.Key) -> Bool { items.contains { $0.id == key } }
    func remove(_ key: OverviewPin.Key) { persist(items.filter { $0.id != key }) }

    func toggle(_ group: RoutingGraph.Group) {
        if contains(group.pinKey) {
            remove(group.pinKey)
        } else if group.canPin {
            persist(items + [OverviewPin(id: group.pinKey, label: group.title)])
        }
    }

    func move(_ key: OverviewPin.Key, by offset: Int) {
        guard let i = items.firstIndex(where: { $0.id == key }),
              items.indices.contains(i + offset) else { return }
        var copy = items
        copy.swapAt(i, i + offset)
        persist(copy)
    }
}

extension RoutingGraph.Group {
    var canPin: Bool { selector != nil && !pinKey.route.isEmpty }

    @MainActor
    func displayedChoice(_ model: AppModel, _ monitor: TelemetryMonitor) -> String? {
        guard enabled else { return nil }
        guard let selector else { return id }
        if !model.isRunning { return preselected(model) ?? defaultTag }
        guard !model.isDirty, !model.overviewLifecycle.pendingApply,
              model.draftSyntaxError == nil else { return nil }
        return monitor.activeTarget(for: selector, connected: true)
    }

    @MainActor
    func canSwitch(_ model: AppModel, _ monitor: TelemetryMonitor) -> Bool {
        selector != nil && model.isRunning && model.runtime.error.isEmpty && model.canEditDraft &&
        !monitor.pendingSelections.contains(id) && displayedChoice(model, monitor) != nil
    }

    @MainActor
    func choose(_ target: String, model: AppModel, monitor: TelemetryMonitor) {
        // A popup can outlive a subscription refresh or a disconnect.
        guard let fresh = model.routingGraph.groups.first(where: { $0.pinKey == pinKey }),
              fresh.canSwitch(model, monitor), let selector = fresh.selector,
              fresh.choices.contains(where: { $0.id == target && $0.enabled }) else { return }
        monitor.selectRoute(selector, target: target, connected: model.isRunning)
    }
}

struct RoutingFlowView: View {
    @ObservedObject var pins: OverviewPins = .shared
    @ObservedObject var model: AppModel
    @ObservedObject var monitor: TelemetryMonitor
    @ObservedObject private var nodeRegions = NodeRegionStore.shared
    var regions = IPRegionDisplay()
    @Binding var focus: RoutingGraph.Focus?
    @State private var expandedRules = Set<String>()
    @State private var expandedGroups = Set<String>()
    @State private var editor: DraftEditorTarget?
    @State private var editingSite: TunnelTestSite?
    @State private var editingSmartSwitch: SelectorAutoEditorTarget?
    @State private var managingSmartSwitch: SelectorAutoManagerTarget?
    @State private var targets = UserDefaults.standard.dictionary(forKey: TunnelTestEditor.key) as? [String: String] ?? [:]
    private let metricWidth: CGFloat = 62

    private var draftPending: Bool { model.isDirty || (model.isRunning && model.overviewLifecycle.pendingApply) }
    private var canOperate: Bool { model.canEditDraft && !draftPending && model.draftSyntaxError == nil }
    private var statusNotice: String? {
        if model.isDirty { return "有未保存的修改，请先保存或撤销。" }
        if !model.isRunning, let error = model.nextExitError { return error + " 可在概览中处理。" }
        if !model.isRunning { return "未连接 · 点选出口将在下次连接时生效" }
        if model.overviewLifecycle.pendingApply { return "配置待应用，切换与测速已暂停。" }
        if !monitor.available { return "正在读取运行中的出口…" }
        return nil
    }

    var body: some View {
        let graph = model.routingGraph
        let active = graph.resolved(focus)
        let choices = graph.groups.flatMap(\.choices)
        let regionRequest = regions.nodeRequest(
            ips: Set(choices.compactMap(\.serverIP)),
            domains: Set(choices.compactMap(\.nodeDomain))
        )
        VStack(alignment: .leading, spacing: 12) {
            if statusNotice != nil || graph.inactiveCount > 0 {
                HStack(spacing: 8) {
                    if let notice = statusNotice {
                        Image(systemName: "info.circle")
                        Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if graph.inactiveCount > 0 {
                        Button("已停用 \(graph.inactiveCount) 条规则") { model.navigateToDestination("rules") }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }.foregroundStyle(.secondary)
            }
            if let error = model.draftSyntaxError {
                Text(error).foregroundStyle(.red)
            } else if graph.steps.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.branch").font(.largeTitle).foregroundStyle(.secondary)
                    Text("暂无启用的分流规则").font(.headline)
                    HStack {
                        Button("编辑规则") { model.navigateToDestination("rules") }
                        Button("查看来源") { model.navigateToDestination("subscriptions") }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                diagram(graph, active)
                Divider()
                footer(graph, active)
            }
        }
        .padding(18)
        .task(id: regionRequest) { await nodeRegions.sync(regionRequest) }
        .sheet(item: $editingSite) { site in TunnelTestEditor(site: site, model: model, settings: $targets) }
        .sheet(item: $editingSmartSwitch) { target in
            SelectorAutoEditor(model: model, routeID: target.routeID, udp: target.udp, title: target.title, policyID: target.policyID)
        }
        .sheet(item: $managingSmartSwitch) { target in
            SelectorAutoManagerSheet(model: model, routeID: target.routeID, udp: target.udp, title: target.title)
        }
        .sheet(item: $editor) { target in DraftItemEditor(model: model, target: target) }
    }

    private func selection(_ group: RoutingGraph.Group) -> String? {
        group.displayedChoice(model, monitor)
    }

    private func diagram(_ graph: RoutingGraph, _ active: RoutingGraph.Focus?) -> some View {
        let selected = graph.steps.firstIndex { .rule($0.id) == active }
        let shared = graph.groups.first { .group($0.id) == active }
        let highlight = Set(selected.map { graph.steps[$0].groups } ?? shared.map { [$0.id] } ?? [])
        let current = Dictionary(graph.groups.compactMap { g in selection(g).map { (g.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let live = model.isRunning && !draftPending && monitor.available
        let resolved = Dictionary(graph.groups.compactMap { g in
            g.resolvedConcreteID(selected: current[g.id], model: model, monitor: monitor, live: live).map { (g.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let hasStrategies = graph.groups.contains { !$0.strategies.isEmpty }
        return GeometryReader { geo in
            let gutter = min(34, max(20, floor(geo.size.width * 0.028)))
            let left = floor(geo.size.width * (hasStrategies ? 0.25 : 0.30))
            let center = floor(geo.size.width * (hasStrategies ? 0.145 : 0.18))
            let strategyWidth = hasStrategies ? floor(geo.size.width * 0.175) : 0
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: gutter) {
                    Text("分流规则").frame(width: left, alignment: .leading)
                    Text("出口组").frame(width: center, alignment: .leading)
                    if hasStrategies {
                        Text("切换策略").frame(width: strategyWidth, alignment: .leading)
                    }
                    HStack(spacing: 6) {
                        Text("可选出口").frame(maxWidth: .infinity, alignment: .leading)
                        Text("连接").frame(width: metricWidth)
                        Text("下载").frame(width: metricWidth)
                    }.padding(.horizontal, 10)
                     .padding(.trailing, 2 + (NSScroller.preferredScrollerStyle == .legacy
                              ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0))
                }.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ScrollViewReader { scroll in
                    HStack(alignment: .top, spacing: gutter) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Label("新连接 · 按顺序匹配", systemImage: "circle.inset.filled")
                                    .font(.caption.weight(.medium)).padding(.leading, 14)
                                    .foregroundStyle(selected == nil ? Color.secondary : Color.accentColor)
                                ForEach(Array(graph.steps.enumerated()), id: \.element.id) { index, step in
                                    ruleRow(step, index: index, selected: selected,
                                            related: shared?.ruleIDs.contains(step.id) == true,
                                            target: graph.groups.first { $0.id == step.groups.first }?.title ?? "未配置") {
                                        focus = .rule(step.id)
                                        if let id = step.groups.first { scroll.scrollTo(FlowAnchor.group(id), anchor: .center) }
                                    }.id(FlowAnchor.rule(step.id))
                                }
                            }.padding(.horizontal, 2).padding(.vertical, 4)
                        }.frame(width: left)
                        ScrollView {
                            VStack(spacing: 18) {
                                ForEach(graph.groups) { group in
                                    groupRow(group, width: center, strategyWidth: strategyWidth, gap: gutter,
                                             selected: current[group.id], resolvedID: resolved[group.id],
                                             focused: highlight.contains(group.id), focusGroup: {
                                        focus = .group(group.id)
                                        if let id = group.ruleIDs.first { scroll.scrollTo(FlowAnchor.rule(id), anchor: .center) }
                                    }, inspect: { id in
                                        focus = .group(id)
                                        scroll.scrollTo(FlowAnchor.group(id), anchor: .center)
                                    })
                                }
                            }.padding(.horizontal, 2).padding(.vertical, 4)
                        }
                    }
                    .backgroundPreferenceValue(FlowFrames.self) { anchors in
                        connections(graph, active, highlight, current, resolved, anchors)
                    }
                    .clipped()
                    .onAppear {
                        if let index = selected {
                            let step = graph.steps[index]
                            if index > 3 { scroll.scrollTo(FlowAnchor.rule(step.id), anchor: .center) }
                            if let id = step.groups.first { scroll.scrollTo(FlowAnchor.group(id), anchor: .center) }
                        } else if let group = shared {
                            scroll.scrollTo(FlowAnchor.group(group.id), anchor: .center)
                            if let id = group.ruleIDs.first { scroll.scrollTo(FlowAnchor.rule(id), anchor: .center) }
                        }
                    }
                }
            }
        }
    }

    private func connections(_ graph: RoutingGraph, _ focus: RoutingGraph.Focus?, _ highlighted: Set<String>,
                             _ current: [String: String], _ resolved: [String: String], _ anchors: FlowFrames.Value) -> some View {
        GeometryReader { geo in
            Canvas { context, size in
                func link(_ a: FlowAnchor, _ b: FlowAnchor, activePath: Bool, lit: Bool) {
                    guard let left = anchors[a], let right = anchors[b] else { return }
                    let from = geo[left], to = geo[right]
                    guard from.midY >= 0, to.midY >= 0, from.midY <= size.height, to.midY <= size.height else { return }
                    let start = CGPoint(x: from.maxX, y: from.midY)
                    let end = CGPoint(x: to.minX - 1, y: to.midY)
                    let middle = (start.x + end.x) / 2
                    let color: Color = lit
                        ? Color.accentColor
                        : (activePath ? Color.secondary.opacity(0.55) : Color(nsColor: .separatorColor).opacity(0.6))
                    let lineWidth: CGFloat = lit ? 2.0 : (activePath ? 1.25 : 0.75)
                    var curve = Path()
                    curve.move(to: start)
                    curve.addCurve(
                        to: CGPoint(x: activePath ? end.x - 4 : end.x, y: end.y),
                        control1: CGPoint(x: middle, y: start.y),
                        control2: CGPoint(x: middle, y: end.y)
                    )
                    context.stroke(curve, with: .color(color), style: StrokeStyle(lineWidth: lineWidth))
                    if activePath {
                        var arrow = Path()
                        arrow.move(to: end)
                        arrow.addLine(to: CGPoint(x: end.x - 6, y: end.y - 3.5))
                        arrow.addLine(to: CGPoint(x: end.x - 6, y: end.y + 3.5))
                        arrow.closeSubpath()
                        context.fill(arrow, with: .color(color))
                    }
                }
                for group in graph.groups {
                    let lit = highlighted.contains(group.id)
                    let concrete = group.concreteChoices
                    if group.strategies.isEmpty {
                        for pass in [false, true] {
                            for choice in concrete {
                                let chosen = choice.id == current[group.id]
                                if chosen == pass {
                                    link(.group(group.id), .choice(group.id, choice.id), activePath: chosen, lit: lit && chosen)
                                }
                            }
                        }
                    } else {
                        let activeStrat = group.activeStrategyID(selected: current[group.id])
                        let resolvedID = resolved[group.id]
                        for pass in [false, true] {
                            for strategy in group.strategies {
                                let isCurrent = activeStrat != nil && strategy.id == activeStrat
                                if isCurrent == pass {
                                    link(.group(group.id), .strategy(group.id, strategy.id), activePath: isCurrent, lit: lit && isCurrent)
                                }
                            }
                        }
                        if let activeStrat {
                            for pass in [false, true] {
                                for choice in concrete {
                                    let isHit = choice.id == resolvedID
                                    if isHit == pass {
                                        link(.strategy(group.id, activeStrat), .choice(group.id, choice.id), activePath: isHit, lit: lit && isHit)
                                    }
                                }
                            }
                        }
                    }
                }
                for pass in [false, true] {
                    for step in graph.steps {
                        for id in step.groups {
                            let lit = focus == .rule(step.id) || focus == .group(id)
                            if lit == pass && (lit || graph.steps.count <= 6) {
                                link(.rule(step.id), .group(id), activePath: true, lit: lit)
                            }
                        }
                    }
                }
            }
        }.allowsHitTesting(false)
    }

    private func ruleRow(_ step: RoutingGraph.Step, index: Int, selected: Int?, related: Bool,
                         target: String, select: @escaping () -> Void) -> some View {
        let hit = index == selected
        let traced = index <= (selected ?? -1)
        let expanded = expandedRules.contains(step.id)
        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottom) {
                Rectangle().frame(width: traced ? 1.5 : 1)
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 6))
            }
            .frame(width: 20, height: index == 0 ? 14 : 18)
            .foregroundStyle(traced ? Color.accentColor : Color(nsColor: .separatorColor))
            .padding(.leading, 11)
            .accessibilityLabel(index == 0 ? "开始匹配" : "未命中后继续匹配")

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Button(action: select) {
                        HStack(spacing: 8) {
                            Text(step.isDefault ? "↳" : String(format: "%02d", index + 1))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .frame(width: 21, height: 21)
                                .foregroundStyle(traced ? Color.accentColor : Color.secondary)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.title).fontWeight(.medium)
                                Text(step.members.count > 1 ? "\(step.summary) · \(step.members.count) 条任一命中" : step.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }.lineLimit(1)
                            Spacer(minLength: 0)
                            if hit {
                                Text(step.isDefault ? "默认" : "命中")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button {
                        select()
                        if expanded { expandedRules.remove(step.id) } else { expandedRules.insert(step.id) }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 18, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .help(expanded ? "收起条件" : "展开匹配条件与来源")
                    .accessibilityLabel(expanded ? "收起匹配条件" : "展开匹配条件")
                }
                if expanded {
                    Divider()
                    Text("\(step.source) · → \(target)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(step.members) { member in
                        if step.members.count > 1 {
                            Text("原规则 \(member.index + 1) · \(member.title)").font(.caption.weight(.medium))
                        }
                        let conditions = RoutingGraph.conditions(model.draftItemObject(for: "rules", at: member.index) ?? [:])
                        ForEach(conditions.isEmpty ? [member.detail] : conditions, id: \.self) { condition in
                            Text(condition).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(9)
            .flowEntityCard(selected: hit || related, cornerRadius: 8)
            .flowAnchor(.rule(step.id))
        }.help("\(step.title) → \(target) · \(step.source)\n\(step.detail)")
    }

    @ViewBuilder
    private func groupActionMenuItems(_ group: RoutingGraph.Group, smartPolicies: [SelectorAutoDraft]) -> some View {
        if group.selector != nil && !group.probeTags.isEmpty && (model.isRunning || !group.nodeIDs.isEmpty) {
            Button {
                expandedGroups.insert(group.id)
                test(group, member: nil, download: false)
            } label: {
                Label("整组测连接", systemImage: "speedometer")
            }
            .disabled(!canTest(group, member: nil, download: false))

            if !group.nodeIDs.isEmpty || group.choices.contains(where: {
                guard let site = $0.site, model.isRunning else { return false }
                return !site.probe(download: true, settings: targets).target.isEmpty
            }) {
                Button {
                    expandedGroups.insert(group.id)
                    test(group, member: nil, download: true)
                } label: {
                    Label("整组测下载", systemImage: "arrow.down.circle")
                }
                .disabled(!canTest(group, member: nil, download: true))
                .help("依次测试可用的下载目标，消耗流量。未设置文件的隧道会跳过。")
            }
            Divider()
        }
        if group.smartSwitchEligible {
            Button {
                if smartPolicies.isEmpty {
                    editingSmartSwitch = SelectorAutoEditorTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title, policyID: nil)
                } else {
                    managingSmartSwitch = SelectorAutoManagerTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title)
                }
            } label: {
                Label(smartPolicies.isEmpty ? "配置智能切换…" : "智能切换策略 (\(smartPolicies.count))…", systemImage: "wand.and.stars")
            }
            .disabled(!model.canEditDraft)
        }
        if !model.isRunning, let request = model.nextExits.first(where: { $0.id == group.pinKey }) {
            Button("取消预选") { model.cancelPreselection(request) }
                .disabled(!model.canCancelPreselection)
        }
        if group.canPin || pins.contains(group.pinKey) {
            let pinned = pins.contains(group.pinKey)
            Divider()
            Button {
                pins.toggle(group)
            } label: {
                Label(pinned ? "从概览取消固定" : "固定到概览", systemImage: pinned ? "pin.slash" : "pin")
            }
        }
    }

    private func groupRow(_ group: RoutingGraph.Group, width: CGFloat, strategyWidth: CGFloat, gap: CGFloat,
                          selected: String?, resolvedID: String?,
                          focused: Bool, focusGroup: @escaping () -> Void,
                          inspect: @escaping (String) -> Void) -> some View {
        let expanded = expandedGroups.contains(group.id)
        let concrete = group.concreteChoices
        let items = group.visibleConcreteChoices(expanded: expanded, resolvedID: resolvedID)
        let activeStratID = group.activeStrategyID(selected: selected)
        let activeStrategy = activeStratID.flatMap { sid in group.strategies.first { $0.id == sid } }
        let pending = monitor.pendingSelections.contains(group.id)
        let canSelect = group.canChoose(model, monitor)
        let unavailable = !group.enabled || (group.selector != nil && selected == nil)
        let label = group.selector == nil
            ? (group.ruleIDs.count > 1 ? "固定 · \(group.ruleIDs.count) 条规则" : "固定出口")
            : (group.ruleIDs.count == 1 ? "1 条规则" : "\(group.ruleIDs.count) 条规则共用")
        let smartPolicies = model.selectorAutos(for: group.pinKey.route, udp: group.pinKey.udp)
        let pinned = pins.contains(group.pinKey)
        let preselectRequest = !model.isRunning ? model.nextExits.first(where: { $0.id == group.pinKey }) : nil
        let preselectInvalid = preselectRequest != nil && !model.isDirty && group.preselected(model) == nil
        let hasActions = group.smartSwitchEligible || preselectRequest != nil || group.canPin || pinned
            || (group.selector != nil && !group.probeTags.isEmpty && (model.isRunning || !group.nodeIDs.isEmpty))

        return HStack(alignment: .top, spacing: gap) {
            FlowHoverSurface { hoveringCard in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 4) {
                        Button(action: focusGroup) {
                            Text(group.title)
                                .fontWeight(.semibold)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("查看使用「\(group.title)」的规则")

                        if group.canPin || pinned {
                            Button {
                                pins.toggle(group)
                            } label: {
                                Image(systemName: pinned ? "pin.fill" : "pin")
                                    .font(.caption)
                                    .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.borderless)
                            .opacity(pinned || hoveringCard ? 1 : 0)
                            .allowsHitTesting(pinned || hoveringCard)
                            .help(pinned ? "从概览移除，不影响出口" : "将此组固定到概览，方便直接切换")
                            .accessibilityLabel((pinned ? "从概览移除" : "固定到概览") + " · " + group.title)
                            .accessibilityIdentifier("flow.pin.\(group.id)")
                        }
                        if hasActions {
                            Menu {
                                groupActionMenuItems(group, smartPolicies: smartPolicies)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .opacity(hoveringCard || focused ? 1 : 0.45)
                            .help("整组测速、智能切换与固定选项")
                            .accessibilityLabel("更多操作 · \(group.title)")
                        }
                    }

                    Text(label).font(.caption).foregroundStyle(.secondary)

                    if model.isRunning, let error = monitor.selectionErrors[group.id] {
                        Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                    } else if unavailable {
                        Text(!group.enabled ? "出口不可用" : (draftPending ? "待应用" : "无法确认当前出口"))
                            .font(.caption).foregroundStyle(.orange)
                    } else if pending {
                        Text("正在切换…").font(.caption).foregroundStyle(.secondary)
                    } else if preselectInvalid {
                        Text("预选已失效").font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(10)
                .frame(width: width - 4, alignment: .leading)
                .flowEntityCard(selected: focused)
                .contextMenu { groupActionMenuItems(group, smartPolicies: smartPolicies) }
            }
            .flowAnchor(.group(group.id))
            .id(FlowAnchor.group(group.id))

            if strategyWidth > 0 {
                if !group.strategies.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(group.strategies.enumerated()), id: \.element.id) { idx, strategy in
                            if idx > 0 {
                                Divider().padding(.leading, 26)
                            }
                            strategyRow(strategy, group: group, active: activeStratID != nil && strategy.id == activeStratID,
                                        selected: selected, resolvedID: resolvedID,
                                        focused: focused, canSelect: canSelect)
                        }
                        if group.smartSwitchEligible {
                            Divider()
                            Button {
                                if smartPolicies.isEmpty {
                                    editingSmartSwitch = SelectorAutoEditorTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title, policyID: nil)
                                } else {
                                    managingSmartSwitch = SelectorAutoManagerTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption2)
                                        .frame(width: 14)
                                    Text(smartPolicies.isEmpty ? "配置智能切换…" : "管理策略…")
                                        .font(.caption)
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(FlowChoiceStyle())
                            .disabled(!model.canEditDraft)
                            .help("配置或管理此出口组的智能切换策略")
                        }
                    }
                    .flowGroupedContainer()
                    .frame(width: strategyWidth, alignment: .leading)
                } else {
                    Color.clear.frame(width: strategyWidth, height: 1)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, choice in
                        if idx > 0 {
                            Divider().padding(.leading, group.selector != nil ? 30 : 12)
                        }
                        choiceRow(choice, group: group,
                                  fixedChosen: activeStratID == "fixed" && selected == choice.id,
                                  strategyResolved: activeStratID != nil && activeStratID != "fixed" && resolvedID == choice.id,
                                  activeStrategyTitle: activeStrategy?.title,
                                  focused: focused, canSelect: canSelect, inspect: inspect)
                    }
                }
                .flowGroupedContainer()

                if concrete.count > 5 {
                    Button(expanded ? "收起" : "展开全部 \(concrete.count) 个出口") {
                        if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .padding(.leading, 4)
                }
            }.frame(maxWidth: .infinity)
        }
    }

    private func strategyRow(_ strategy: RoutingGraph.Strategy, group: RoutingGraph.Group, active: Bool,
                             selected: String?, resolvedID: String?, focused: Bool, canSelect: Bool) -> some View {
        let offline = !model.isRunning
        let live = model.isRunning && !draftPending && monitor.available
        let preselected = strategy.targetTag != nil && group.preselected(model) == strategy.targetTag
        let isSmart: Bool = {
            if case .smart = strategy.kind { return true }
            return false
        }()
        let icon: String = {
            switch strategy.kind {
            case .fixed: return "pin"
            case .urltest: return "bolt.horizontal"
            case .smart: return "wand.and.stars"
            }
        }()
        let smartStatus: SmartSwitchRuntimeStatus? = {
            guard case let .smart(_, _, autoTag, _) = strategy.kind, live else { return nil }
            return monitor.smartSwitches.values.first { $0.autoTag == autoTag }
        }()
        let subtitle: String? = {
            switch strategy.kind {
            case .fixed:
                return nil
            case .urltest:
                if active && offline && preselected { return "下次连接生效" }
                if active && live && resolvedID == nil { return "等待测速…" }
                return nil
            case .smart:
                if let st = smartStatus {
                    if !st.error.isEmpty { return "异常：\(st.error)" }
                    if !active && !st.active { return "待命" }
                    if !st.matchedRule.isEmpty {
                        return st.latencyMS > 0 ? "\(st.matchedRule) · \(st.latencyMS) ms" : st.matchedRule
                    }
                    if !st.detail.isEmpty { return st.detail }
                }
                if active && offline && preselected { return "下次连接生效" }
                return nil
            }
        }()
        let canPickStrategy: Bool = {
            guard canSelect else { return false }
            switch strategy.kind {
            case .fixed:
                guard !active else { return false }
                return (resolvedID ?? group.concreteChoices.first(where: \.enabled)?.id) != nil
            case .urltest, .smart:
                return !(active && (!offline || preselected))
            }
        }()
        let tooltip: String = {
            switch strategy.kind {
            case .fixed: return "固定选择：手动锁定单个出口（也可以直接点右侧节点）"
            case .urltest: return "自动选优：按延迟测速自动选择最快出口"
            case let .smart(_, _, _, mode):
                return "智能切换（\(mode == "script" ? "Starlark 脚本" : "规则探针")）：\(strategy.title)"
            }
        }()

        return FlowHoverSurface { hovering in
            Button {
                if !focused { focus = .group(group.id) }
                switch strategy.kind {
                case .fixed:
                    if let target = resolvedID ?? group.concreteChoices.first(where: \.enabled)?.id {
                        group.pick(target, offline: offline, model: model, monitor: monitor)
                    }
                case .urltest, .smart:
                    if let target = strategy.targetTag {
                        group.pick(target, offline: offline, model: model, monitor: monitor)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(strategy.title)
                            .font(.callout)
                            .fontWeight(active ? .semibold : .regular)
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption2)
                                .lineLimit(1)
                                .foregroundStyle(smartStatus?.error.isEmpty == false ? Color.orange : Color.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if active && !(hovering && isSmart) {
                        Image(systemName: "checkmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.trailing, (hovering && isSmart) ? (active && live ? 34 : 18) : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlowChoiceStyle())
            .disabled(!canPickStrategy)
            .help(tooltip)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .overlay(alignment: .trailing) {
                if case let .smart(policyID, policyKey, _, _) = strategy.kind, hovering {
                    HStack(spacing: 4) {
                        if active && live {
                            Button {
                                monitor.triggerSmartSwitch(routeID: policyKey, groupTag: group.id)
                            } label: {
                                Image(systemName: "arrow.clockwise").font(.caption2).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("立即经物理网卡重新探测")
                            .accessibilityLabel("重新探测 · \(strategy.title)")
                        }
                        Button {
                            editingSmartSwitch = SelectorAutoEditorTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title, policyID: policyID)
                        } label: {
                            Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canEditDraft)
                        .help("编辑智能切换策略「\(strategy.title)」")
                        .accessibilityLabel("编辑策略 · \(strategy.title)")
                    }
                    .padding(.trailing, 8)
                }
            }
            .flowRowHighlight(selected: active, focused: focused)
            .padding(2)
        }
        .flowAnchor(.strategy(group.id, strategy.id))
    }

    private func choiceRow(_ choice: RoutingGraph.Choice, group: RoutingGraph.Group,
                           fixedChosen: Bool, strategyResolved: Bool, activeStrategyTitle: String?,
                           focused: Bool, canSelect: Bool, inspect: @escaping (String) -> Void) -> some View {
        let selectable = group.selector != nil
        let offline = !model.isRunning
        let preselected = group.preselected(model) == choice.id
        let live = model.isRunning && !draftPending && monitor.available
        let highlighted = fixedChosen || strategyResolved
        return HStack(spacing: 6) {
            Button {
                guard canSelect, choice.enabled else { return }
                if !focused { focus = .group(group.id) }
                // Clicking a concrete node always switches to Fixed Selection on that node.
                group.pick(choice.id, offline: offline, model: model, monitor: monitor)
            } label: {
                HStack(spacing: 6) {
                    if selectable {
                        Group {
                            if fixedChosen {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(live || preselected ? Color.accentColor : Color.secondary)
                            } else if strategyResolved {
                                Image(systemName: "arrow.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(live ? Color.accentColor : Color.secondary)
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: 14, height: 14)
                    }
                    let rawTitle = choice.site?.name ?? choice.title
                    let flagInfo = nodeRegions.region(
                        serverIP: choice.serverIP,
                        nodeDomain: choice.nodeDomain,
                        enabled: regions.enabled,
                        resolveDomains: regions.resolveNodeRegions
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            if let flagInfo {
                                Text(flagInfo.location.flag)
                                    .fixedSize()
                                    .accessibilityLabel(flagInfo.summary)
                            }
                            Text(flagInfo?.nodeTitle(rawTitle) ?? rawTitle)
                                .lineLimit(1)
                                .fontWeight(highlighted ? .medium : .regular)
                        }
                        if strategyResolved, let stratTitle = activeStrategyTitle {
                            Text(live ? stratTitle : "\(stratTitle) · 兜底")
                                .font(.caption2)
                                .foregroundStyle(live ? Color.accentColor : Color.secondary)
                        } else if !choice.enabled {
                            Text("不可用").font(.caption2).foregroundStyle(.orange)
                        } else if selectable && fixedChosen && !model.isRunning && preselected {
                            Text("下次连接").font(.caption2).foregroundStyle(Color.accentColor)
                        } else if choice.tunnel {
                            Text("WireGuard").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(FlowChoiceStyle())
            .disabled(!selectable || !choice.enabled || !canSelect || (fixedChosen && (!offline || preselected)))
            .accessibilityIdentifier("flow.select.\(group.id).\(choice.id)")
            .help({
                let base = selectable
                    ? (strategyResolved ? "当前由「\(activeStrategyTitle ?? "策略")」选中；点击可固定到此出口" : "点击以固定选择切换到「\(choice.title)」")
                    : choice.title
                guard let info = nodeRegions.region(
                    serverIP: choice.serverIP,
                    nodeDomain: choice.nodeDomain,
                    enabled: regions.enabled,
                    resolveDomains: regions.resolveNodeRegions
                ) else { return base }
                let detail = nodeRegions.help(
                    serverIP: choice.serverIP,
                    nodeDomain: choice.nodeDomain,
                    region: info,
                    enabled: regions.enabled,
                    resolveDomains: regions.resolveNodeRegions
                )
                return base + "\n" + detail
            }())
            if let child = choice.child {
                Button("选节点") { inspect(child) }.buttonStyle(.link).controlSize(.small)
            }
            if let site = choice.site {
                Button { editingSite = site } label: { Image(systemName: "gearshape").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless).help("设置此隧道的连接和下载地址")
                    .accessibilityLabel("设置 \(site.name) 测速目标")
            }
            ForEach([false, true], id: \.self) { download in
                Group {
                    if !choice.isVirtual && !group.blocked && choice.enabled &&
                        (choice.tunnel || choice.nodeID != nil || (!download && model.isRunning)) {
                        probeButton(group, choice, download: download)
                    } else {
                        Color.clear.frame(height: 22)
                    }
                }.frame(width: metricWidth)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .flowRowHighlight(selected: highlighted, focused: focused)
        .padding(2)
        .flowAnchor(.choice(group.id, choice.id))
    }

    private func canTest(_ group: RoutingGraph.Group, member: RoutingGraph.Choice?, download: Bool) -> Bool {
        guard canOperate, group.enabled, !group.blocked else { return false }
        guard let member else {
            return group.choices.contains { choice in
                if let site = choice.site, site.probe(download: download, settings: targets).target.isEmpty { return false }
                return canTest(group, member: choice, download: download)
            }
        }
        guard member.enabled, !member.isVirtual else { return false }
        if let site = member.site {
            let probe = site.probe(download: download, settings: targets)
            return model.isRunning && monitor.available && !monitor.testingTunnels.contains(probe.key)
                && site.accepts(probe.target, download: download)
        }
        if download || !model.isRunning {
            guard let id = member.nodeID else { return false }
            return !model.probeInProgress(scope: "nodes", objectID: id, download: download)
        }
        guard monitor.available, selection(group) != nil, !monitor.testingDelayTags.contains(member.id) else { return false }
        return group.selector != nil || monitor.proxies[group.id] != nil
    }

    private func test(_ group: RoutingGraph.Group, member: RoutingGraph.Choice?, download: Bool) {
        let choices = member.map { [$0] } ?? group.choices
        var tags: [String] = []
        var nodes: [String] = []
        for choice in choices where canTest(group, member: choice, download: download) {
            if let site = choice.site {
                monitor.testTunnel(site.probe(download: download, settings: targets))
            } else if model.isRunning && !download {
                tags.append(choice.id)
            } else if let id = choice.nodeID {
                nodes.append(id)
            }
        }
        if !tags.isEmpty { monitor.testRouteDelays(groups: [], targets: tags) }
        if member != nil, let id = nodes.first {
            model.runProbe(kind: "speedtest", nodeID: id, download: download)
        } else if !nodes.isEmpty {
            model.runAllNodeProbes(download: download, nodeIDs: nodes)
        }
    }

    private func probeButton(_ group: RoutingGraph.Group, _ choice: RoutingGraph.Choice, download: Bool) -> some View {
        let title = download ? "测下载" : "测连接"
        let probe = choice.site?.probe(download: download, settings: targets)
        let live = !download && model.isRunning
        let key = "nodes:" + (choice.nodeID ?? "") + (download ? ":download" : ":connect")
        let busy: Bool
        let running: Bool
        let failed: Bool
        let metric: String?
        let help: String
        let configure: Bool
        var stale = false
        if let probe {
            let last = monitor.tunnelResults[probe.key]
            let result = last?.id == probe.target ? last : nil
            busy = monitor.testingTunnels.contains(probe.key)
            running = monitor.runningTunnels.contains(probe.key)
            failed = result?.ok == false
            configure = probe.target.isEmpty || choice.site?.accepts(probe.target, download: download) != true
            metric = configure ? "设目标" : (model.isRunning ? result?.compact : "待连接")
            help = (configure ? "设置隧道内的 HTTPS " + (download ? "文件直链" : "连接地址") : probe.target)
                + "\n" + (result?.text ?? (model.isRunning ? "仅使用此隧道" : "连接 Steer 后可测试"))
        } else if live {
            busy = monitor.testingDelayTags.contains(choice.id)
            running = monitor.runningDelayTags.contains(choice.id)
            failed = monitor.failedDelayTags.contains(choice.id)
            metric = !draftPending && monitor.available ? monitor.delayMS(for: choice.id).map { "\($0) ms" } : nil
            help = "通过此出口测延迟，保留手选出口"
            configure = false
        } else {
            let result = model.latestProbePresentation(scope: "nodes", objectID: choice.nodeID ?? "", download: download)
            busy = model.activeProbeKeys.contains(key)
            running = model.runningProbeKeys.contains(key)
            failed = result?.ok == false
            metric = result?.compact.replacingOccurrences(of: " (过期)", with: "*")
            stale = result?.stale == true
            help = (download ? "单独测试节点下载速度，会消耗流量" : "单独测试已保存的代理节点，不启动隧道")
                + (result.map { "\n" + $0.text } ?? "")
            configure = false
        }
        let label = busy ? (running ? "测速中…" : "排队中") : (failed ? "重试" : (metric ?? title))
        let enabled = !busy && (configure || canTest(group, member: choice, download: download))
        let showIconOnly = !busy && !failed && metric == nil && !configure
        let color: Color = !enabled ? .secondary : (failed ? .red : (stale ? .orange : .secondary))
        return Button {
            if configure { editingSite = choice.site }
            else { test(group, member: choice, download: download) }
        } label: {
            Group {
                if showIconOnly {
                    Image(systemName: download ? "arrow.down.circle" : "speedometer")
                        .font(.caption)
                        .foregroundStyle(enabled ? Color.secondary : Color.secondary.opacity(0.4))
                } else {
                    Text(label)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(configure ? Color.accentColor : color)
                }
            }
            .frame(width: metricWidth, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlowChoiceStyle())
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel("\(choice.title) \(title) \(label)")
        .accessibilityIdentifier("flow.\(download ? "download" : "connect").\(group.id).\(choice.id)")
    }

    private func footer(_ graph: RoutingGraph, _ active: RoutingGraph.Focus?) -> some View {
        let step = graph.steps.first { .rule($0.id) == active }
        let group = graph.groups.first { .group($0.id) == active || $0.id == step?.groups.first }
        let selected = group.flatMap { selection($0) }
        let live = model.isRunning && !draftPending && monitor.available
        let stratTitle = group.flatMap { g -> String? in
            guard !g.strategies.isEmpty, let sid = g.activeStrategyID(selected: selected) else { return nil }
            return g.strategies.first(where: { $0.id == sid })?.title
        }
        let resolvedChoice = group.flatMap { g -> RoutingGraph.Choice? in
            if let rid = g.resolvedConcreteID(selected: selected, model: model, monitor: monitor, live: live) {
                return g.concreteChoices.first { $0.id == rid }
            }
            return g.choices.first { $0.id == selected }
        }
        let resolvedTitle = resolvedChoice.map {
            nodeRegions.decoratedTitle(
                $0.site?.name ?? $0.title,
                serverIP: $0.serverIP,
                nodeDomain: $0.nodeDomain,
                enabled: regions.enabled,
                resolveDomains: regions.resolveNodeRegions
            )
        }
        var titles: [String] = []
        for value in [step?.title, group?.title, stratTitle, resolvedTitle].compactMap({ $0 }) where value != titles.last {
            titles.append(value)
        }
        let path = titles.joined(separator: " → ")
        return HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { idx, segment in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        Text(segment)
                            .fontWeight(idx == titles.count - 1 ? .semibold : .regular)
                            .foregroundStyle(idx == titles.count - 1 ? .primary : .secondary)
                            .lineLimit(1)
                    }
                }.help(path)
                let total = monitor.testingDelayTags.count + monitor.testingTunnels.count + model.activeProbeKeys.count
                let running = monitor.runningDelayTags.count + monitor.runningTunnels.count + model.runningProbeKeys.count
                if total > 0 {
                    Text("后台测速 · \(running) 项进行中 · \(max(0, total - running)) 项排队").font(.caption)
                } else if let step {
                    Text(step.source + " · " + step.detail).help(step.detail)
                        .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                } else if let group {
                    let titles = graph.steps.filter { group.ruleIDs.contains($0.id) }.map(\.title).joined(separator: "、")
                    Text("关联规则 · " + titles).lineLimit(1).font(.caption).foregroundStyle(.secondary).help(titles)
                }
            }
            Spacer()
            if model.isBatchNodeProbeRunning {
                Button("停止批量节点测速") { model.stopRemainingNodeProbes() }
                    .disabled(model.stoppingBatchNodeProbes)
                    .help("保留正在进行的测试和单独点选的任务，跳过批量队列里的剩余节点")
            }
            if let step, step.members.count > 1 {
                Menu("编辑原规则") {
                    ForEach(step.members) { member in
                        Button("\(member.index + 1) · \(member.title)") {
                            guard let object = model.draftItemObject(for: "rules", at: member.index) else { return }
                            editor = DraftEditorTarget(key: "rules", index: member.index, title: member.title, object: object)
                        }
                    }
                }.fixedSize().disabled(!model.canEditDraft)
            } else if let step {
                Button("编辑此规则") {
                    guard let object = model.draftItemObject(for: "rules", at: step.index) else { return }
                    editor = DraftEditorTarget(key: "rules", index: step.index, title: step.title, object: object)
                }.disabled(!model.canEditDraft)
            } else {
                Button("管理规则") { model.navigateToDestination("rules") }
            }
        }.frame(minHeight: 36)
    }
}
