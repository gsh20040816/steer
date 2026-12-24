// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

struct ConfigurationInspection: Decodable, Sendable {
    let loaded: Bool
    let configuration: [String: JSONValue]

    func formatted(section: String) async throws -> String {
        let value: JSONValue
        if section.isEmpty { value = .object(configuration) }
        else if let selected = configuration[section] { value = .object([section: selected]) }
        else { throw BackendClientError.processFailed("未找到所选部分") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

enum InspectionTab: String, CaseIterable {
    case candidate = "配置预览"
    case loaded = "本次加载"
    case sources = "来源"
    case draft = "工作副本"
}

struct ConfigurationView: View {
    @ObservedObject var model: AppModel
    @State var tab: InspectionTab = .candidate

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("配置详情", selection: $tab) {
                ForEach(InspectionTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            switch tab {
            case .candidate, .loaded:
                if tab == .loaded && !model.isRunning {
                    VStack(spacing: 12) {
                        Image(systemName: "pause.circle").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Steer 未连接").font(.headline)
                        Text("连接后可查看本次实际加载的配置。").foregroundStyle(.secondary)
                        Button("查看配置预览") { tab = .candidate }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ConfigurationSnapshotView(model: model, loaded: tab == .loaded)
                        .id(tab)
                }
            case .sources:
                ConfigurationSourcesView(model: model)
            case .draft:
                DraftConfigurationEditor(model: model)
            }
        }.padding(20)
    }
}

private struct ConfigurationSnapshotView: View {
    @ObservedObject var model: AppModel
    let loaded: Bool
    @State private var response: ConfigurationInspection?
    @State private var failure = false
    @State private var refresh = UUID()
    @State private var readAt: Date?

    private struct Request: Equatable {
        let refresh: UUID
        let version: String
        let document: String
        let nodes: SubscriptionNodeInventory
    }

    private var request: Request {
        Request(refresh: refresh, version: loaded ? model.runtime.generationID : model.savedRevision,
                document: loaded ? "" : model.rawJSON, nodes: loaded ? .empty : model.subscriptionNodeInventory)
    }

    var body: some View {
        let key = request
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(loaded ? "sing-box 实际加载" : "sing-box 预览", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                if !loaded && model.isDirty { Text("含未保存修改").foregroundStyle(.orange) }
                Spacer()
                if let readAt { Text(readAt, style: .time).foregroundStyle(.secondary) }
                Button("刷新") { refresh = UUID() }.controlSize(.small)
            }
            Text(loaded ? "显示内核启动时的输入。出口的实际选择见「概览」或「分流与出口」。" :
                    "由工作副本和本机订阅节点生成。预选不会改写默认值。WireGuard 地址与控制端口在启动时确定。")
                .font(.callout).foregroundStyle(.secondary)
            if let response {
                ConfigurationJSONView(snapshot: response).id(readAt)
            } else if failure {
                VStack(spacing: 10) {
                    Text(loaded ? "未能读取当前内核，请检查连接后刷新。" : "无法生成预览，请先校验工作副本和订阅节点。")
                    if !loaded { Button("校验工作副本") { model.validate() }.disabled(model.isBusy || model.draftSyntaxError != nil) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: key) {
            response = nil
            readAt = nil
            failure = false
            do {
                let result = try await model.inspectConfiguration(loaded: loaded)
                guard !Task.isCancelled, key == request else { return }
                response = result
                readAt = Date()
            } catch {
                if !Task.isCancelled && key == request { failure = true }
            }
        }
    }
}

struct ConfigurationJSONView: View {
    let snapshot: ConfigurationInspection
    @State private var section = ""
    @State private var text = ""
    private let names = ["route":"分流", "dns":"DNS", "inbounds":"入口", "outbounds":"出口",
                         "endpoints":"WireGuard", "log":"日志", "experimental":"实验选项", "http_clients":"HTTP 客户端"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("显示部分", selection: $section) {
                    Text("全部 JSON").tag("")
                    ForEach(snapshot.configuration.keys.sorted(), id: \.self) { key in
                        Text(names[key] ?? key).tag(key)
                    }
                }.labelsHidden().frame(width: 145)
                Spacer()
                Label("已隐藏凭据，仍含域名和 IP", systemImage: "eye.slash").font(.callout).foregroundStyle(.secondary)
                Button("复制所示 JSON") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }.disabled(text.isEmpty).controlSize(.small)
            }
            ReadOnlyJSON(text: text)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 0.5))
        }.task(id: section) {
            let key = section
            text = ""
            let output = try? await snapshot.formatted(section: key)
            guard !Task.isCancelled, section == key else { return }
            text = output ?? ""
        }
    }
}

// NSTextView keeps selection and Find available without accepting edits or
// retaining an undo stack of possibly sensitive configuration snapshots.
private struct ReadOnlyJSON: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let view = NSTextView.scrollableTextView()
        if let editor = view.documentView as? NSTextView {
            editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            editor.textContainerInset = NSSize(width: 10, height: 10)
            editor.isEditable = false
            editor.isSelectable = true
            editor.usesFindBar = true
            editor.allowsUndo = false
            editor.isRichText = false
        }
        return view
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let editor = view.documentView as? NSTextView, editor.string != text else { return }
        editor.string = text
        editor.scrollToBeginningOfDocument(nil)
    }
}

// Compare with the last loaded/saved editor snapshot, never with a possibly
// unrelated running generation. Values (especially credentials) stay out of rows.
enum DraftEdits {
    typealias Object = [String: JSONValue]

    static func compare(saved: String, current: String) async throws -> [IntentDiffChange] {
        let decoder = JSONDecoder()
        let old = try decoder.decode(Object.self, from: Data(saved.utf8))
        let new = try decoder.decode(Object.self, from: Data(current.utf8))
        var changes: [IntentDiffChange] = []
        func fields(_ lhs: Object, _ rhs: Object) -> [String] {
            Set(lhs.keys).union(rhs.keys).filter { lhs[$0] != rhs[$0] }.sorted()
        }
        func indexed(_ rows: [JSONValue]) -> (order: [String], values: [String: Object])? {
            var values: [String: Object] = [:]
            var order: [String] = []
            for row in rows {
                guard let object = row.objectValue, let id = object["id"]?.stringValue,
                      !id.isEmpty, values[id] == nil else { return nil }
                values[id] = object
                order.append(id)
            }
            return (order, values)
        }
        for key in fields(old, new) {
            let lhs = old[key], rhs = new[key]
            if lhs?.arrayValue != nil || rhs?.arrayValue != nil,
               let a = indexed(lhs?.arrayValue ?? []), let b = indexed(rhs?.arrayValue ?? []) {
                for id in b.order + a.order.filter({ b.values[$0] == nil }) {
                    let before = a.values[id], after = b.values[id]
                    guard before != after else { continue }
                    let action = before == nil ? "added" : (after == nil ? "removed" : "modified")
                    changes.append(.init(section: key, action: action, idValue: id,
                                         name: (after ?? before)?["name"]?.stringValue,
                                         fields: action == "modified" ? fields(before ?? [:], after ?? [:]) : []))
                }
                if a.order.filter({ b.values[$0] != nil }) != b.order.filter({ a.values[$0] != nil }) {
                    changes.append(.init(section: key, action: "reordered"))
                }
            } else {
                changes.append(.init(section: key, action: "modified",
                                     fields: fields(lhs?.objectValue ?? [:], rhs?.objectValue ?? [:])))
            }
        }
        return changes
    }
}

struct ConfigurationOrigin {
    let section: String
    let label: String
    let reference: String
    let owner: String
    let enabled: Bool
    func matches(_ text: String) -> Bool {
        if text.isEmpty || [label, owner, reference].contains(where: { $0.localizedCaseInsensitiveContains(text) }) {
            return true
        }
        // A compiled member combines a route tag and a node ID. Show both
        // origins when this tag is pasted from sing-box JSON.
        if text.hasPrefix("steer-route-") {
            if section == "节点" { return text.hasSuffix("-node-" + reference) }
            if section == "出口" {
                return text.hasPrefix(reference + "-node-") || text.hasPrefix(reference + "-udp-node-") ||
                    text.hasPrefix(reference + "-smart-") || text.hasPrefix(reference + "-udp-smart-") ||
                    ["-udp", "-auto", "-udp-auto", "-smart", "-udp-smart"].contains { text == reference + $0 }
            }
        }
        if text.hasPrefix("steer-dns-") {
            if section == "DNS" { return text.hasPrefix("steer-dns-" + reference + "-via-") || text.hasPrefix(reference + "-pool-") }
            if section == "出口" && reference.hasPrefix("steer-route-") {
                return text.hasSuffix("-via-" + reference.dropFirst("steer-route-".count))
            }
        }
        return false
    }

    @MainActor static func rows(_ model: AppModel) -> [ConfigurationOrigin] {
        let subs = model.draftItems(for: "subscriptions")
        let names = Dictionary(subs.map { ($0.identifier, $0.title) }, uniquingKeysWith: { first, _ in first })
        let sections = [("rules", "分流规则"), ("routes", "出口"), ("nodes", "节点"),
                        ("dns_profiles", "DNS"), ("rule_sets", "规则集"),
                        ("wireguard_tunnels", "WireGuard"), ("local_proxies", "本地入口")]
        var result: [ConfigurationOrigin] = []
        for (key, title) in sections {
            let items = key == "nodes" ? model.nodeItems : model.draftItems(for: key)
            for item in items {
                let source = item.sourceSubscription ?? ""
                let owner = source.isEmpty ? "本地配置" : names[source] ?? "订阅已移除"
                let identifier = item.identifier
                let ref: String
                switch key {
                case "routes" where item.kind != "block": ref = "steer-route-" + identifier
                case "wireguard_tunnels": ref = "steer-wg-" + identifier
                case "local_proxies": ref = "steer-local-" + identifier
                case "rule_sets": ref = "steer-ruleset-" + identifier
                default: ref = identifier
                }
                var label = item.title
                if key == "rules" {
                    let rule = model.draftItemObject(for: key, at: item.index)
                    if rule?["default"]?.boolValue == true { label = "其他流量" }
                    else if (rule?["name"]?.stringValue ?? "").isEmpty && rule?["url"] == nil {
                        label = item.detail
                    }
                }
                result.append(Self(section: title, label: label, reference: ref,
                                   owner: owner, enabled: item.enabled))
            }
        }
        for sub in subs {
            let hosts = model.draftItemObject(for: "subscriptions", at: sub.index)?["dns_hosts"]?.objectValue ?? [:]
            for domain in hosts.keys.sorted() {
                result.append(Self(section: "静态映射", label: domain, reference: sub.identifier,
                                   owner: sub.title, enabled: sub.enabled))
            }
        }
        for group in model.dnsLocalGroups {
            result.append(Self(section: "DNS", label: "解析组 · " + model.dnsAddress(group.key.profile),
                               reference: group.key.tag, owner: "本地修改 · " + model.dnsOutletTitle(group.outlet), enabled: true))
        }
        result.append(Self(section: "设置", label: "基础设置", reference: "main", owner: "本地配置", enabled: true))
        result.append(Self(section: "DNS", label: "引导 DNS", reference: "steer-dns-bootstrap", owner: "本地配置", enabled: true))
        result.append(Self(section: "系统", label: "虚拟网卡入口", reference: "steer-tun", owner: "Steer 自动生成", enabled: true))
        if model.draftItems(for: "routes").contains(where: { $0.enabled && $0.kind == "direct" }) {
            result.append(Self(section: "系统", label: "网络登录与本地域名解析", reference: "steer-dns-local-dhcp",
                               owner: "Steer 自动生成", enabled: true))
        }
        return result
    }
}

struct ConfigurationSourcesView: View {
    @ObservedObject var model: AppModel
    @State private var filter = ""
    @State private var section = ""
    @State private var edits: [IntentDiffChange]?

    private func subscriptionName(_ id: String?) -> String {
        guard let id else { return "无" }
        return model.draftItems(for: "subscriptions").first { $0.identifier == id }?.title ?? "订阅已移除"
    }

    var body: some View {
        if model.draftSyntaxError != nil {
            Text("请先在「工作副本」中修复 JSON 格式。").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    subscriptions
                    if model.isDirty { localEdits }
                    inventory
                }.padding(.trailing, 4)
            }
        }
    }

    private var subscriptions: some View {
        let items = model.draftItems(for: "subscriptions")
        let imported = model.importedRuleSource
        let target = model.selectedRuleSource
        let paused = items.contains { $0.identifier == target && !$0.enabled }
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if items.isEmpty { Text("没有外部来源，当前使用本地配置。").foregroundStyle(.secondary) }
                else {
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                        GridRow {
                            Text("来源").frame(maxWidth: .infinity, alignment: .leading)
                            Text("自动应用节点")
                            Text("自动应用规则")
                            Text("下载出口")
                        }.font(.callout).foregroundStyle(.secondary)
                        ForEach(items) { item in
                            let scope = model.subscriptionScope(item)
                            GridRow {
                                Text(item.title + (item.enabled ? "" : " · 已停用")).fontWeight(.medium)
                                scopeLabel(scope.nodes, enabled: item.enabled)
                                scopeLabel(scope.rules, enabled: item.enabled)
                                Text(model.subscriptionDownloadLabel(item)).lineLimit(2)
                            }
                        }
                    }
                    Divider()
                    Text("现有订阅规则 · " + subscriptionName(imported) + "     规则更新来源 · " + subscriptionName(target) + (paused ? "（已暂停）" : ""))
                        .font(.callout)
                    if imported != target && !paused {
                        Text(target == nil ? "已关闭规则自动更新，现有规则仍保留。" : "更新来源已切换，新规则同步成功后才会替换现有规则。")
                            .font(.callout).foregroundStyle(.orange)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        } label: {
            HStack {
                Label("同步范围", systemImage: "arrow.down.circle")
                Spacer()
                Button("管理来源") { model.navigateToDestination("subscriptions") }.controlSize(.small)
            }
        }
    }

    private func scopeLabel(_ value: Bool, enabled: Bool) -> some View {
        Text(value ? (enabled ? "开启" : "已暂停") : "关闭")
            .foregroundStyle(value && enabled ? Color.accentColor : Color.secondary)
    }

    private var localEdits: some View {
        let baseline = model.savedDraftBaseline
        let current = model.rawJSON
        return GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if let edits {
                    if edits.isEmpty { Text("未检测到对象或字段变化。").foregroundStyle(.secondary) }
                    ForEach(edits) { edit in
                        HStack(alignment: .firstTextBaseline) {
                            Text(edit.actionLabel).foregroundStyle(.orange)
                            Text(edit.sectionLabel)
                            Text(edit.name.flatMap { $0.isEmpty ? nil : $0 } ?? edit.idValue ?? "").fontWeight(.medium)
                            Spacer()
                            Text(edit.fieldsSummary).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("暂时无法对比上次保存的版本。").foregroundStyle(.secondary)
                }
            }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(8)
        } label: {
            Label("本地未保存修改", systemImage: "pencil")
        }.task(id: [baseline ?? "", current]) {
            edits = nil
            guard let baseline else { return }
            let result = try? await DraftEdits.compare(saved: baseline, current: current)
            if !Task.isCancelled { edits = result }
        }
    }

    private var inventory: some View {
        let all = ConfigurationOrigin.rows(model)
        let visible = all.filter { row in
            (section.isEmpty || row.section == section) && row.matches(filter)
        }
        return LazyVStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("工作副本来源", systemImage: "list.bullet").font(.headline)
                Text("\(visible.count) 项").foregroundStyle(.secondary)
                Spacer()
                Picker("分类", selection: $section) {
                    Text("全部类型").tag("")
                    ForEach(Set(all.map(\.section)).sorted(), id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width: 125)
                TextField("搜索名称、标识或来源", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 225)
            }
            Text("按对象显示归属，含已停用项。可粘贴 JSON 中的出口标签查找对应的组和节点。")
                .font(.callout).foregroundStyle(.secondary)
            if !model.subscriptionNodeError.isEmpty {
                Text("订阅节点清单读取失败，来源列表可能不完整。").font(.callout).foregroundStyle(.orange)
            }
            if visible.isEmpty { Text("没有匹配的配置项。").foregroundStyle(.secondary).padding(.vertical, 16) }
            ForEach(visible.indices, id: \.self) { index in
                let row = visible[index]
                Divider()
                HStack {
                    Text(row.section).font(.callout).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.label + (row.enabled ? "" : " · 已停用")).lineLimit(2)
                        Text(row.reference).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
                    }.textSelection(.enabled)
                    Spacer()
                    Text(row.owner).foregroundStyle(.secondary).lineLimit(2)
                }.padding(.vertical, 1)
            }
        }
    }
}
