// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import Darwin
import AppKit

enum LocalProxyListenClassification: String, Codable {
    case loopback
    case nonLoopback = "non_loopback"
    case invalid
}

private func parsedIPv4Bytes(_ value: String) -> [UInt8]? {
    var address = in_addr()
    guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
    return Swift.withUnsafeBytes(of: &address) { Array($0) }
}

private func parsedIPv6Bytes(_ value: String) -> [UInt8]? {
    var literal = value
    if let zoneStart = literal.firstIndex(of: "%") {
        let zone = literal[literal.index(after: zoneStart)...]
        guard !zone.isEmpty, !zone.contains("%") else { return nil }
        literal = String(literal[..<zoneStart])
    }
    var address = in6_addr()
    guard literal.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
    return Swift.withUnsafeBytes(of: &address) { Array($0) }
}

func classifyLocalProxyListen(_ value: String) -> LocalProxyListenClassification {
    if let bytes = parsedIPv4Bytes(value) {
        return bytes.first == 127 ? .loopback : .nonLoopback
    }
    guard let bytes = parsedIPv6Bytes(value) else { return .invalid }
    return bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1 ? .loopback : .nonLoopback
}

struct GeoCatalogPresentation: Equatable {
    let category: String
    let attribute: String?
}

func geoCatalogPresentation(_ name: String) -> GeoCatalogPresentation {
    guard let separator = name.firstIndex(of: "@") else {
        return GeoCatalogPresentation(category: name, attribute: nil)
    }
    return GeoCatalogPresentation(
        category: String(name[..<separator]),
        attribute: String(name[name.index(after: separator)...])
    )
}

func geoCatalogMatches(_ catalog: [String], query: String, limit: Int = 40) -> [String] {
    guard limit > 0 else { return [] }
    let terms = query
        .split(whereSeparator: \.isWhitespace)
        .map(String.init)
    var seen = Set<String>()
    var matches: [String] = []
    for name in catalog where seen.insert(name).inserted {
        guard terms.allSatisfy({ name.localizedCaseInsensitiveContains($0) }) else { continue }
        matches.append(name)
        if matches.count == limit { break }
    }
    return matches
}

struct DraftEditorTarget: Identifiable {
    let id = UUID()
    let key: String
    let index: Int?
    let title: String
    let object: [String: JSONValue]
    let focusOption: String?

    init(key: String, index: Int?, title: String, object: [String: JSONValue], focusOption: String? = nil) {
        self.key = key
        self.index = index
        self.title = title
        self.object = object
        self.focusOption = focusOption
    }
}

struct DraftItemEditor: View {
    @ObservedObject var model: AppModel
    let target: DraftEditorTarget
    @Environment(\.dismiss) private var dismiss
    @State private var object: [String: JSONValue]
    @State private var fileMode: Bool
    @State private var sourceFile: URL?
    @State private var errorMessage = ""
    @State private var managingSmartSwitch: SelectorAutoManagerTarget?

    private var isManagedSelector: Bool {
        target.key == "routes" && RouteSelector.isManaged(target.object)
    }

    init(model: AppModel, target: DraftEditorTarget) {
        self.model = model
        self.target = target
        var initial = target.object
        let local = target.key == "subscriptions" && LocalSourceFile.isLocal(draftString(initial, "url"))
        if local { initial["url"] = .string("") }
        _object = State(initialValue: initial)
        _fileMode = State(initialValue: local)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(target.title)
                        .font(.title2.weight(.semibold))
                    if let option = target.focusOption, !option.isEmpty {
                        Label("已定位字段：\(localizedFieldOptionLabel(option))", systemImage: "scope")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            .padding(20)
            Divider()

            Form {
                switch target.key {
                case "nodes":
                    SharedNodeDraftForm(object: $object)
                case "wireguard_tunnels":
                    WireGuardDraftForm(object:$object)
                case "routes":
                    if isManagedSelector {
                        Section("托管出口组") {
                            if let selector = model.routeSelector(in: object) {
                                let concrete = selector.members.filter { !$0.isVirtual }
                                ForEach(Array(concrete.enumerated()), id: \.offset) { index, member in
                                    LabeledContent(index == 0 ? "默认出口" : "可选出口", value: member.label)
                                }
                            }
                            Label("成员由订阅维护。可在「分流与出口」预选或切换出口。", systemImage: "lock.fill")
                                .foregroundStyle(.secondary)
                            let routeID = draftString(object, "id")
                            if !routeID.isEmpty {
                                let count = model.selectorAutos(for: routeID, udp: false).count
                                Button {
                                    managingSmartSwitch = SelectorAutoManagerTarget(
                                        id: routeID,
                                        udp: false,
                                        title: draftString(object, "name").isEmpty ? routeID : draftString(object, "name")
                                    )
                                } label: {
                                    Label(count > 0 ? "管理智能切换策略 (\(count))…" : "配置智能切换…", systemImage: "wand.and.stars")
                                }
                            }
                        }
                    } else {
                        RouteDraftForm(
                            model: model,
                            object: $object,
                            editingIndex: target.index,
                            originalKind: target.object["kind"]?.stringValue ?? "",
                            onManageSmartSwitch: target.index != nil ? { managingSmartSwitch = $0 } : nil
                        )
                    }
                case "dns_profiles":
                    DNSDraftForm(model: model, object: $object)
                case "local_proxies":
                    LocalProxyDraftForm(object: $object)
                case "rules":
                    if target.object["default"]?.boolValue == true {
                        DefaultRuleDraftForm(model: model, object: $object)
                    } else {
                        RuleDraftForm(model: model, object: $object)
                    }
                case "rule_sets":
                    RuleSetDraftForm(model: model, object: $object)
                case "subscriptions":
                    SubscriptionDraftForm(object: $object, model: model, fileMode: $fileMode,
                                          sourceFile: $sourceFile, original: draftString(target.object, "url"))
                default:
                    Section {
                        Label("该对象没有可用的原生编辑器。", systemImage: "exclamationmark.triangle")
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 12) {
                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
                Spacer()
                Button(isManagedSelector ? "关闭" : "取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if target.key == "subscriptions", model.canStartSubscriptionEdit {
                    let scope = SubscriptionScope(object)
                    let automatic = model.automaticDownloadID(id: draftString(object, "id"), url: draftString(object, "url"))
                    let canSync = (object["enabled"]?.boolValue ?? true) && (scope.nodes || scope.rules)
                        && (fileMode || model.downloadBlock(route: draftString(object, "download_route"), automatic: automatic) == nil)
                    if canSync { Button("仅保存") { save(sync: false, persist: true) } }
                    Button(canSync ? "保存并同步" : "保存") { save(sync: canSync, persist: true) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else if !isManagedSelector {
                    Button("保存到工作副本") { save() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(minWidth: isManagedSelector ? 480 : 760, minHeight: isManagedSelector ? 320 : 680)
        .sheet(item: $managingSmartSwitch) { target in
            SelectorAutoManagerSheet(model: model, routeID: target.routeID, udp: target.udp, title: target.title)
        }
    }

    private func save(sync: Bool = false, persist: Bool = false) {
        var value = normalizedObject(object, key: target.key)
        if target.key == "subscriptions" {
            if persist && !model.canStartSubscriptionEdit { return }
            if let index = target.index, model.draftItemObject(for: target.key, at: index) != target.object {
                errorMessage = "来源已更新，请关闭后重新编辑"
                return
            }
            let defaultName: String
            if fileMode {
                let token: String
                do {
                    if let sourceFile { token = try LocalSourceFile.register(sourceFile) }
                    else { token = draftString(target.object, "url") }
                } catch { errorMessage = error.localizedDescription; return }
                guard let filename = LocalSourceFile.name(token) else {
                    errorMessage = "请选择本地文件"
                    return
                }
                defaultName = filename
                value["url"] = .string(token)
                value.removeValue(forKey: "download_route")
                value.removeValue(forKey: "update_interval")
            } else {
                let address = draftString(value, "url").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URLComponents(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                      let host = url.host, !host.isEmpty else {
                    errorMessage = "请输入完整的 HTTP 或 HTTPS 订阅地址"
                    return
                }
                defaultName = host
                value["url"] = .string(address)
            }
            if draftString(value, "name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                value["name"] = .string(defaultName)
            }
        }
        if target.key == "routes", let problem = model.selectorProblem(in: value) {
            errorMessage = problem
            return
        }
        let saved: Bool
        if let index = target.index {
            saved = model.replaceDraftItem(in: target.key, at: index, object: value)
        } else {
            saved = model.appendDraftItem(to: target.key, object: value)
        }
        if saved {
            if sync, let id = value["id"]?.stringValue {
                model.offerSubscriptionSync(id)
                model.saveAndSyncSubscription()
            } else if persist { model.saveDraft() }
            dismiss()
        } else {
            errorMessage = "无法更新工作副本"
        }
    }
}

struct NodeImportSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var document = ""
    @State private var errorMessage = ""
    @State private var previewItems: [NodeImportPreviewItem] = []
    @State private var skipped = 0
    @State private var skippedReasons: [NodeImportSkippedReason] = []
    @State private var hasPreview = false

    private var selectedCount: Int { previewItems.filter(\.selected).count }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导入节点")
                    .font(.title2.weight(.semibold))
                Text("可粘贴分享链接列表、Base64、sing-box JSON 或 Mihomo 配置。")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()
            Form {
                if hasPreview {
                    Section {
                        HStack {
                            Label("\(previewItems.count) 个可导入节点", systemImage: "checklist")
                            Spacer()
                            Button(selectedCount == previewItems.count ? "取消全选" : "全选") {
                                let selected = selectedCount != previewItems.count
                                for index in previewItems.indices { previewItems[index].selected = selected }
                            }
                        }
                        if skipped > 0 {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(
                                    "已跳过 \(skipped) 个无法识别或字段不完整的条目",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                ForEach(Array(skippedReasons.prefix(3).enumerated()), id: \.offset) { _, reason in
                                    Text(reason.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .foregroundStyle(.orange)
                        }
                        Text("预览只显示安全摘要；密码、Token、私钥及其他凭据不会显示。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("解析结果")
                    }
                    ForEach($previewItems) { $item in
                        Section {
                            HStack(alignment: .top, spacing: 12) {
                                Toggle("选择", isOn: $item.selected)
                                    .labelsHidden()
                                VStack(alignment: .leading, spacing: 8) {
                                    TextField("显示名称", text: $item.name)
                                    LabeledContent("协议", value: item.protocolName.uppercased())
                                    LabeledContent("服务器", value: item.server)
                                    LabeledContent("端口", value: item.port.formatted())
                                    LabeledContent("TLS", value: item.tlsVerification)
                                }
                            }
                        } header: {
                            Text(item.name.isEmpty ? "未命名节点" : item.name)
                        }
                    }
                } else {
                    Section("分享链接") {
                        TextEditor(text: $document)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 260)
                        Text("支持 VLESS、VMess、Trojan、Hysteria、TUIC、Shadowsocks、SOCKS、HTTP 与 SSH 等分享格式。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if hasPreview {
                    Button("返回修改") {
                        hasPreview = false
                        previewItems = []
                        skipped = 0
                        skippedReasons = []
                        errorMessage = ""
                    }
                    Button("导入所选（\(selectedCount)）") {
                        let preview = NodeImportPreview(items: previewItems, skipped: skipped, skippedReasons: skippedReasons)
                        if model.confirmNodeImport(preview) {
                            dismiss()
                        } else {
                            errorMessage = model.message
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedCount == 0 || model.isBusy)
                } else {
                    Button("解析并预览") {
                        Task {
                            errorMessage = ""
                            if let preview = await model.previewNodeImport(document) {
                                previewItems = preview.items
                                skipped = preview.skipped
                                skippedReasons = preview.skippedReasons
                                hasPreview = true
                            } else {
                                errorMessage = model.message
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 720, minHeight: 560)
    }
}

struct NodeExportSheet: View {
    @ObservedObject var model: AppModel
    let item: DraftItem
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var errorMessage = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导出节点链接")
                    .font(.title2.weight(.semibold))
                Text(item.title)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label("分享链接包含完整节点凭据，请仅通过可信渠道保存或分享。", systemImage: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                if link.isEmpty && errorMessage.isEmpty {
                    HStack {
                        ProgressView()
                        Text("正在生成分享链接…")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(link)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(20)
            Divider()
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("复制链接") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(link, forType: .string)
                    model.message = "节点分享链接已复制到剪贴板"
                }
                .buttonStyle(.borderedProminent)
                .disabled(link.isEmpty)
            }
            .padding(16)
        }
        .frame(minWidth: 680, minHeight: 340)
        .task {
            guard link.isEmpty else { return }
            if let exported = await model.exportNode(item) {
                link = exported
            } else {
                errorMessage = model.message
            }
        }
    }
}

// The controls remain native SwiftUI, while their field matrix, enum values,
// conditional visibility and allowed-option set come from the generated Go
// UI contract.
private struct SharedNodeDraftForm: View {
    @Binding var object: [String: JSONValue]

    private var type: String { draftString(object, "type") }
    private var typeBinding: Binding<String> {
        Binding(
            get: { type },
            set: { value in
                var updated = object
                SteerUISpec.applyNodeType(value, to: &updated)
                object = updated
            }
        )
    }

    var body: some View {
        Section("基本信息") {
            Picker("协议", selection: typeBinding) {
                if type.isEmpty { Text("缺失（需修复）").foregroundStyle(.red).tag("") }
                ForEach(SteerUISpec.contract.nodeTypes) { option in
                    Text(option.label).tag(option.value)
                }
            }
            fields(section: "general")
        }
        if hasVisibleFields(section: "protocol") {
            Section("认证与协议") { fields(section: "protocol") }
        }
        if hasVisibleFields(section: "transport") {
            Section("传输") { fields(section: "transport") }
        }
        if hasVisibleFields(section: "tls") {
            Section("TLS / REALITY") { fields(section: "tls") }
        }
        if hasVisibleFields(section: "advanced") {
            Section("高级协议参数") { fields(section: "advanced") }
        }
    }

    @ViewBuilder
    private func fields(section: String) -> some View {
        ForEach(SteerUISpec.nodeFields(for: type, section: section).filter(visible)) { field in
            fieldControl(field)
        }
    }

    @ViewBuilder
    private func fieldControl(_ field: UIFieldSpec) -> some View {
        let label = localizedLabel(field)
        switch field.control {
        case "boolean":
            Toggle(label, isOn: nodeBoolBinding(field))
        case "integer":
            TextField(label, value: nodeIntBinding(field), format: .number)
        case "select":
            Picker(label, selection: nodeStringBinding(field)) {
                ForEach(field.options) { option in Text(localizedOptionLabel(option)).tag(option.value) }
            }
        case "select-integer":
            Picker(label, selection: nodeIntBinding(field)) {
                ForEach(field.options) { option in Text(localizedOptionLabel(option)).tag(Int(option.value) ?? 0) }
            }
        case "string-list":
            MultilineStringListEditor(
                label: label,
                text: stringListBinding($object, field.key),
                example: field.placeholder.contains(",") ? "" : field.placeholder
            )
        case "password" where field.multiline:
            LabeledContent(label) {
                TextEditor(text: stringBinding($object, field.key))
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 76)
            }
        case "password":
            SecureField(label, text: stringBinding($object, field.key, required: field.isRequired(for: type)))
        default:
            TextField(label, text: stringBinding($object, field.key, required: field.isRequired(for: type)), prompt: prompt(field))
        }
    }

    private func visible(_ field: UIFieldSpec) -> Bool {
        guard let condition = field.when else { return true }
        let current = SteerUISpec.effectiveNodeFieldValue(
            key: condition.field,
            nodeType: type,
            in: object
        )?.stringValue ?? ""
        return condition.values.contains(current)
    }

    private func hasVisibleFields(section: String) -> Bool {
        SteerUISpec.nodeFields(for: type, section: section).contains(where: visible)
    }

    private func prompt(_ field: UIFieldSpec) -> Text? {
        field.placeholder.isEmpty ? nil : Text(field.placeholder)
    }

    private func localizedLabel(_ field: UIFieldSpec) -> String {
        field.zhCN ?? localizedFieldOptionLabel(field.key, fallback: field.label)
    }

    private func localizedOptionLabel(_ option: UIChoice) -> String {
        if let zhCN = option.zhCN, !zhCN.isEmpty { return zhCN }
        switch option.label {
        case "Default": return "默认"
        case "None": return "无"
        case "System default": return "系统默认"
        default: return option.label
        }
    }

    private func nodeStringBinding(_ field: UIFieldSpec) -> Binding<String> {
        Binding(
            get: { SteerUISpec.effectiveNodeFieldValue(field, in: object)?.stringValue ?? "" },
            set: { value in
                if value.isEmpty {
                    object.removeValue(forKey: field.key)
                } else {
                    object[field.key] = .string(value)
                }
            }
        )
    }

    private func nodeIntBinding(_ field: UIFieldSpec) -> Binding<Int> {
        Binding(
            get: {
                Int(SteerUISpec.effectiveNodeFieldValue(field, in: object)?.numberValue ?? 0)
            },
            set: { object[field.key] = .number(Double($0)) }
        )
    }

    private func nodeBoolBinding(_ field: UIFieldSpec) -> Binding<Bool> {
        Binding(
            get: { SteerUISpec.effectiveNodeFieldValue(field, in: object)?.boolValue ?? false },
            set: { object[field.key] = .bool($0) }
        )
    }
}

private struct SelectorMemberSection: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]

    private var memberIDs: [String] { draftStringList(object, "members") }

    private func update(_ change: (inout [String]) -> Void) {
        var ids = memberIDs
        change(&ids)
        object["members"] = .array(ids.map(JSONValue.string))
    }

    var body: some View {
        let members = model.routeSelector(in: object)?.members ?? []
        let selected = Set(memberIDs)
        let candidates = model.selectorCandidates(excluding: draftString(object, "id"))
            .filter { !selected.contains($0.identifier) }
        Section {
            ForEach(Array(members.enumerated()), id: \.offset) { index, member in
                HStack {
                    Text(member.label)
                    if index == 0 { Text("默认").font(.caption).foregroundStyle(.secondary) }
                    if !member.enabled { Text("不可用").font(.caption).foregroundStyle(.red) }
                    Spacer()
                    Button {
                        update { $0.swapAt(index, index - 1) }
                    } label: { Label("上移", systemImage: "arrow.up") }
                    .disabled(index == 0)
                    Button {
                        update { $0.swapAt(index, index + 1) }
                    } label: { Label("下移", systemImage: "arrow.down") }
                    .disabled(index + 1 >= members.count)
                    Button(role: .destructive) {
                        update { $0.remove(at: index) }
                    } label: { Label("移除", systemImage: "trash") }
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
            }
            Menu {
                ForEach(candidates) { item in
                    Button(model.draftReferenceLabel(item, in: "routes")) {
                        update { $0.append(item.identifier) }
                    }
                }
            } label: {
                Label("添加出口", systemImage: "plus.circle.fill")
            }
            .disabled(candidates.isEmpty)
            if let problem = model.selectorProblem(in: object) {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("出口组成员")
        } footer: {
            Text("可添加多个已启用的直连、WireGuard 或代理路由，首项为默认出口。代理路由需取消独立 UDP 节点。在分流规则中选择此组后，使用同一组的规则会一起切换。")
        }
    }
}

private struct RouteDraftForm: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]
    let editingIndex: Int?
    let originalKind: String
    var onManageSmartSwitch: ((SelectorAutoManagerTarget) -> Void)? = nil

    private var kind: String { draftString(object, "kind") }
    private var isSystemRoute: Bool { ["direct", "block"].contains(originalKind) }
    private var routeID: String { draftString(object, "id") }
    private var isSelectorMember: Bool { model.isSelectorMember(routeID) }
    private var primaryNodeIDs: [String] { RouteNodePool.primaryNodeIDs(in: object) }
    private var udpNodeIDs: [String] { RouteNodePool.udpNodeIDs(in: object) }
    private var poolUDPSet: Set<String> {
        let primary = Set(primaryNodeIDs)
        return Set(udpNodeIDs.filter { primary.contains($0) })
    }
    private var legacyExternalUDPNodeID: String {
        guard poolUDPSet.isEmpty else { return "" }
        let primary = Set(primaryNodeIDs)
        return udpNodeIDs.first(where: { !primary.contains($0) }) ?? ""
    }
    private var selectedDetourID: String { draftString(object, "detour") }
    private var selectableNodeGroups: [(id: String, title: String, items: [DraftItem])] {
        model.routeNodeCandidateGroups
    }
    private var addableNodeGroups: [(id: String, title: String, items: [DraftItem])] {
        let selected = Set(primaryNodeIDs)
        return selectableNodeGroups.compactMap { group in
            let available = group.items.filter { !selected.contains($0.identifier) }
            return available.isEmpty ? nil : (id: group.id, title: group.title, items: available)
        }
    }
    private var selectableDetours: [DraftItem] { model.routeDetourCandidates(editingRouteID: routeID) }

    private func nodeItem(for identifier: String) -> DraftItem? {
        model.nodeItems.first(where: { $0.identifier == identifier })
    }

    private func nodeLabel(_ identifier: String) -> String {
        guard let item = nodeItem(for: identifier) else {
            return "未知节点"
        }
        return model.draftReferenceLabel(item, in: "nodes")
    }

    private func detourLabel(_ identifier: String) -> String {
        guard let item = model.draftItems(for: "routes").first(where: { $0.identifier == identifier }) else {
            return "未知路由"
        }
        return model.draftReferenceLabel(item, in: "routes")
    }

    private var selectedTunnelID: String { draftString(object, "tunnel") }
    private var enabledTunnels: [DraftItem] {
        model.draftItems(for: "wireguard_tunnels").filter(\.enabled)
    }

    private var poolSummaryText: String {
        if primaryNodeIDs.isEmpty { return "未选节点" }
        if !poolUDPSet.isEmpty {
            return "已选 \(primaryNodeIDs.count) 个节点 · UDP \(poolUDPSet.count) 个"
        }
        if !legacyExternalUDPNodeID.isEmpty {
            return "已选 \(primaryNodeIDs.count) 个节点 · 独立 UDP 1 个"
        }
        return "已选 \(primaryNodeIDs.count) 个节点"
    }

    var body: some View {
        Section("路由") {
            if originalKind == "direct" {
                LabeledContent("状态") {
                    Label("系统必需 · 始终启用", systemImage: "lock.fill")
                        .foregroundStyle(.green)
                }
            } else {
                Toggle("启用路由", isOn: boolBinding($object, "enabled"))
                    .disabled(isSelectorMember && draftBool(object, "enabled"))
            }
            TextField("名称", text: stringBinding($object, "name"))
            if isSystemRoute {
                LabeledContent("类型", value: kind == "direct" ? "Direct" : "Reject")
            } else {
                Picker("类型", selection: stringBinding($object,"kind",required:true)) {
                    Text("Single 节点").tag("single")
                    Text("WireGuard 隧道").tag("wireguard")
                    if draftString(object, "source_subscription").isEmpty {
                        Text("出口组").tag("selector")
                    }
                }
                .disabled(isSelectorMember)
            }
            if isSystemRoute {
                Text("系统路由类型固定；可以修改显示名称。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        if kind == "selector" {
            SelectorMemberSection(model: model, object: $object)
        }
        if kind == "wireguard" {
            Section("WireGuard 出口") {
                Picker("隧道", selection: stringBinding($object, "tunnel", required: true)) {
                    Text("请选择隧道").tag("")
                    ForEach(enabledTunnels) { item in
                        Text(item.title).tag(item.identifier)
                    }
                    if !selectedTunnelID.isEmpty,
                       !enabledTunnels.contains(where: { $0.identifier == selectedTunnelID }) {
                        let missingLabel = model.draftItems(for: "wireguard_tunnels")
                            .first(where: { $0.identifier == selectedTunnelID })?.title ?? "未知隧道"
                        Text("\(missingLabel) · 不可用")
                            .foregroundStyle(.red)
                            .tag(selectedTunnelID)
                    }
                }
            }
        }
        if kind == "single" {
            Section {
                if primaryNodeIDs.isEmpty {
                    Label("尚未选择候选节点，请至少添加一个节点。", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                } else {
                    ForEach(Array(primaryNodeIDs.enumerated()), id: \.element) { index, nodeID in
                        candidateNodeRow(index: index, nodeID: nodeID, total: primaryNodeIDs.count)
                    }
                }

                HStack {
                    Menu {
                        ForEach(addableNodeGroups, id: \.id) { group in
                            Section(group.title) {
                                ForEach(group.items) { item in
                                    Button {
                                        addCandidateNode(item)
                                    } label: {
                                        let proto = item.kind.isEmpty ? "" : " (\(item.kind.uppercased()))"
                                        Text("\(model.draftReferenceLabel(item, in: "nodes"))\(proto)")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("添加节点", systemImage: "plus.circle.fill")
                    }
                    .disabled(addableNodeGroups.isEmpty)

                    Spacer()

                    Text(poolSummaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !legacyExternalUDPNodeID.isEmpty {
                    legacyExternalUDPRow
                }
            } header: {
                Text("候选节点池")
            } footer: {
                Text("按从上到下的优先顺序展示；包含 2 个及以上节点时支持实时热切换与「自动选优」；勾选 UDP 的节点将作为独立 UDP 节点池（未勾选时 UDP 默认跟随主节点）。")
            }

            Section("出口关系") {
                Picker("前置路由", selection: stringBinding($object, "detour")) {
                    Text("直连（无前置）").tag("")
                    ForEach(selectableDetours) { item in
                        Text(model.draftReferenceLabel(item, in: "routes")).tag(item.identifier)
                    }
                    if !selectedDetourID.isEmpty,
                       !selectableDetours.contains(where: { $0.identifier == selectedDetourID }) {
                        Text("\(detourLabel(selectedDetourID)) · \(model.routeDetourProblem(routeID: routeID, detourID: selectedDetourID) ?? "无效")")
                            .foregroundStyle(.red)
                            .tag(selectedDetourID)
                    }
                }
                if let problem = model.routeDetourProblem(routeID: routeID, detourID: selectedDetourID) {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                Text("非空时先连接前置路由，再连接当前节点。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        if let onManageSmartSwitch, !routeID.isEmpty, (kind == "selector" || kind == "single") {
            let primaryMembers = model.selectorMemberChoices(for: routeID, udp: false)
            let udpMembers = kind == "single" ? model.selectorMemberChoices(for: routeID, udp: true) : []
            if primaryMembers.count >= 2 || udpMembers.count >= 2 {
                let routeTitle = draftString(object, "name").isEmpty ? routeID : draftString(object, "name")
                Section("智能切换") {
                    if primaryMembers.count >= 2 {
                        let count = model.selectorAutos(for: routeID, udp: false).count
                        Button {
                            onManageSmartSwitch(SelectorAutoManagerTarget(id: routeID, udp: false, title: routeTitle))
                        } label: {
                            Label(count > 0 ? "管理智能切换策略 (\(count))…" : "配置智能切换规则 / 脚本…", systemImage: "wand.and.stars")
                        }
                    }
                    if udpMembers.count >= 2 {
                        let udpCount = model.selectorAutos(for: routeID, udp: true).count
                        Button {
                            onManageSmartSwitch(SelectorAutoManagerTarget(id: routeID, udp: true, title: "\(routeTitle) · UDP"))
                        } label: {
                            Label(udpCount > 0 ? "管理 UDP 智能切换策略 (\(udpCount))…" : "配置 UDP 智能切换…", systemImage: "wand.and.stars")
                        }
                    }
                    Text("可配置多条规则探针或 Starlark 脚本策略，仅保存在本机。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func candidateNodeRow(index: Int, nodeID: String, total: Int) -> some View {
        let item = nodeItem(for: nodeID)
        let problem = model.nodeReferenceProblem(nodeID)
        HStack(spacing: 10) {
            Text("\(index + 1).")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(nodeLabel(nodeID))
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if let proto = item?.kind, !proto.isEmpty {
                        Text(proto.uppercased())
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            Toggle("UDP", isOn: udpToggleBinding(for: nodeID))
                .toggleStyle(.checkbox)
                .disabled(isSelectorMember && !poolUDPSet.contains(nodeID))
                .help(isSelectorMember ? "出口组成员不能设置独立 UDP 节点" : "将该节点加入此路由的独立 UDP 节点池")

            HStack(spacing: 4) {
                Button {
                    moveCandidateNode(at: index, offset: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("上移")

                Button {
                    moveCandidateNode(at: index, offset: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index + 1 >= total)
                .help("下移")

                Button(role: .destructive) {
                    removeCandidateNode(at: index)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("移除")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var legacyExternalUDPRow: some View {
        let legacyID = legacyExternalUDPNodeID
        let legacyProblem = model.nodeReferenceProblem(legacyID)
        let canJoinPool = nodeItem(for: legacyID)?.enabled == true && !primaryNodeIDs.contains(legacyID)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("独立 UDP 节点（旧版）", selection: legacyUDPNodeBinding) {
                    Text("同主节点（清除）").tag("")
                    ForEach(selectableNodeGroups, id: \.id) { group in
                        Section(group.title) {
                            ForEach(group.items) { item in
                                Text(model.draftReferenceLabel(item, in: "nodes")).tag(item.identifier)
                            }
                        }
                    }
                    if !legacyID.isEmpty,
                       !selectableNodeGroups.contains(where: { group in
                           group.items.contains { $0.identifier == legacyID }
                       }) {
                        Text("\(nodeLabel(legacyID)) · \(legacyProblem ?? "无效")")
                            .foregroundStyle(.red)
                            .tag(legacyID)
                    }
                }
                if canJoinPool {
                    Button("加入节点池") {
                        promoteLegacyUDPNode(legacyID)
                    }
                    .buttonStyle(.borderless)
                    .help("将此节点加入主候选节点池并启用其 UDP 开关")
                }
            }
            if let legacyProblem {
                Label("UDP 节点：\(legacyProblem)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Text("当前路由使用池外的旧版独立 UDP 节点；可继续保留、切换、清除或加入上方候选池。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var legacyUDPNodeBinding: Binding<String> {
        Binding(
            get: { legacyExternalUDPNodeID },
            set: { newValue in
                var updated = object
                if newValue.isEmpty {
                    RouteNodePool.normalize(
                        &updated,
                        primaryIDs: primaryNodeIDs,
                        udpSelection: poolUDPSet,
                        externalLegacyUDPNodeID: nil
                    )
                } else if primaryNodeIDs.contains(newValue) {
                    RouteNodePool.normalize(
                        &updated,
                        primaryIDs: primaryNodeIDs,
                        udpSelection: [newValue],
                        externalLegacyUDPNodeID: nil
                    )
                } else {
                    RouteNodePool.normalize(
                        &updated,
                        primaryIDs: primaryNodeIDs,
                        udpSelection: [],
                        externalLegacyUDPNodeID: newValue
                    )
                }
                object = updated
            }
        )
    }

    private func addCandidateNode(_ item: DraftItem) {
        var nextPrimary = primaryNodeIDs
        guard !nextPrimary.contains(item.identifier) else { return }
        nextPrimary.append(item.identifier)
        var nextUDP = poolUDPSet
        let promoteLegacy = item.identifier == legacyExternalUDPNodeID
        if !isSelectorMember && (promoteLegacy || (legacyExternalUDPNodeID.isEmpty && RouteNodePool.shouldAutoEnableUDP(protocolType: item.kind))) {
            nextUDP.insert(item.identifier)
        }
        var updated = object
        RouteNodePool.normalize(
            &updated,
            primaryIDs: nextPrimary,
            udpSelection: nextUDP,
            externalLegacyUDPNodeID: (nextUDP.isEmpty && !promoteLegacy) ? legacyExternalUDPNodeID : nil
        )
        object = updated
    }

    private func promoteLegacyUDPNode(_ nodeID: String) {
        var nextPrimary = primaryNodeIDs
        if !nextPrimary.contains(nodeID) {
            nextPrimary.append(nodeID)
        }
        var nextUDP = poolUDPSet
        nextUDP.insert(nodeID)
        var updated = object
        RouteNodePool.normalize(
            &updated,
            primaryIDs: nextPrimary,
            udpSelection: nextUDP,
            externalLegacyUDPNodeID: nil
        )
        object = updated
    }

    private func moveCandidateNode(at index: Int, offset: Int) {
        let destination = index + offset
        guard primaryNodeIDs.indices.contains(index), primaryNodeIDs.indices.contains(destination) else { return }
        var nextPrimary = primaryNodeIDs
        nextPrimary.swapAt(index, destination)
        var updated = object
        RouteNodePool.normalize(
            &updated,
            primaryIDs: nextPrimary,
            udpSelection: poolUDPSet,
            externalLegacyUDPNodeID: poolUDPSet.isEmpty ? legacyExternalUDPNodeID : nil
        )
        object = updated
    }

    private func removeCandidateNode(at index: Int) {
        guard primaryNodeIDs.indices.contains(index) else { return }
        var nextPrimary = primaryNodeIDs
        let removed = nextPrimary.remove(at: index)
        var nextUDP = poolUDPSet
        nextUDP.remove(removed)
        var updated = object
        RouteNodePool.normalize(
            &updated,
            primaryIDs: nextPrimary,
            udpSelection: nextUDP,
            externalLegacyUDPNodeID: nextUDP.isEmpty ? legacyExternalUDPNodeID : nil
        )
        object = updated
    }

    private func udpToggleBinding(for nodeID: String) -> Binding<Bool> {
        Binding(
            get: { poolUDPSet.contains(nodeID) },
            set: { enabled in
                var nextUDP = poolUDPSet
                if enabled {
                    nextUDP.insert(nodeID)
                } else {
                    nextUDP.remove(nodeID)
                }
                var updated = object
                RouteNodePool.normalize(
                    &updated,
                    primaryIDs: primaryNodeIDs,
                    udpSelection: nextUDP,
                    externalLegacyUDPNodeID: enabled ? nil : (nextUDP.isEmpty ? legacyExternalUDPNodeID : nil)
                )
                object = updated
            }
        )
    }
}

private struct DNSDraftForm: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]
    private var proto: String { draftString(object, "protocol") }
    private var protocolSpec: UIDNSProtocolSpec? { SteerUISpec.dnsProtocol(proto) }
    private var protocolBinding: Binding<String> {
        Binding(
            get: { proto },
            set: { value in
                var updated = object
                SteerUISpec.applyDNSProtocol(value, to: &updated)
                object = updated
            }
        )
    }

    var body: some View {
        Section("DNS Profile") {
            Toggle("启用 Profile", isOn: boolBinding($object, "enabled"))
            TextField("名称", text: stringBinding($object, "name"))
            Picker("协议", selection: protocolBinding) {
                if proto.isEmpty { Text("缺失（需修复）").foregroundStyle(.red).tag("") }
                ForEach(SteerUISpec.contract.dnsProtocols) { option in
                    Text(option.label).tag(option.value)
                }
            }
            TextField("服务器", text: stringBinding($object, "server", required: true), prompt: Text("1.1.1.1"))
            TextField("端口", value: intBinding($object, "server_port"), format: .number)
            Picker("查询出口", selection: stringBinding($object, "query_route")) {
                Text("跟随业务路由（默认）").tag("")
                ForEach(model.draftItems(for: "routes").filter { $0.enabled && $0.kind != "block" }) { route in
                    Text(model.dnsOutletTitle(route.identifier)).tag(route.identifier)
                }
            }
            Text("解析组的本地设置优先。使用 WireGuard 时，请确认上游地址在隧道允许范围内。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("域名解析策略", selection: stringBinding($object, "domain_strategy")) {
                Text("跟随默认").tag("")
                ForEach(SteerUISpec.contract.bootstrapStrategies) { option in
                    Text(option.displayLabel).tag(option.value)
                }
            }
        }
        if protocolSpec?.fields.isEmpty == false {
            Section("加密传输") {
                if protocolSpec?.fields.contains("tls_server_name") == true {
                    TextField("TLS 服务器名", text: stringBinding($object, "tls_server_name", required: true), prompt: Text("one.one.one.one"))
                }
                if protocolSpec?.fields.contains("path") == true {
                    TextField("HTTP 路径", text: stringBinding($object, "path"), prompt: Text("/dns-query"))
                }
                if protocolSpec?.fields.contains("insecure") == true {
                    Toggle("跳过证书验证", isOn: boolBinding($object, "insecure"))
                }
            }
        }
    }
}

private struct LocalProxyDraftForm: View {
    @Binding var object: [String: JSONValue]
    private var listen: String { draftString(object, "listen") }
    private var listenClassification: LocalProxyListenClassification { classifyLocalProxyListen(listen) }

    var body: some View {
        Section("本地入口") {
            Toggle("启用入口", isOn: boolBinding($object, "enabled"))
            TextField("名称", text: stringBinding($object, "name"))
            Picker("协议", selection: stringBinding($object, "protocol", required: true)) {
                if draftString(object, "protocol").isEmpty {
                    Text("缺失（需修复）").foregroundStyle(.red).tag("")
                }
                ForEach(SteerUISpec.contract.localProxyProtocols) { option in
                    Text(option.label).tag(option.value)
                }
            }
            TextField("监听地址", text: stringBinding($object, "listen", required: true), prompt: Text("127.0.0.1"))
            TextField("监听端口", value: intBinding($object, "listen_port"), format: .number)
        }
        if listenClassification == .nonLoopback {
            Section {
                Label("该监听地址可能允许局域网或公网客户端连接；必须同时设置用户名和密码。", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } header: {
                Text("暴露范围警告")
            }
        } else if listenClassification == .invalid && !listen.isEmpty {
            Section {
                Label("监听地址必须是 IPv4 或 IPv6 地址，不能填写域名。", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
            }
        }
        Section("认证（可选）") {
            TextField("用户名", text: stringBinding($object, "username"))
            SecureField("密码", text: stringBinding($object, "password"))
            Text("用户名和密码必须同时设置；仅限本机访问时可以不设置认证。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct MultilineStringListEditor: View {
    let label: String
    let example: String
    @Binding private var text: String
    @State private var draftText: String

    init(label: String, text: Binding<String>, example: String) {
        self.label = label
        self.example = example
        _text = text
        _draftText = State(initialValue: text.wrappedValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.callout.weight(.medium))
            TextEditor(text: $draftText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 82)
            Text(example.isEmpty ? "每行一个完整条目；逗号属于条目正文。" : "每行一个完整条目；逗号属于条目正文。示例：\(example)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: draftText) { text = $0 }
        .onChange(of: text) { value in
            let normalizedDraft = DraftStringListCodec.text(from: DraftStringListCodec.values(from: draftText))
            if value != normalizedDraft { draftText = value }
        }
    }
}

private struct MatchListEditor: View {
    let label: String
    let key: String
    let example: String
    let catalogLabel: String
    let catalogPrefix: String
    let catalog: [String]
    @Binding var object: [String: JSONValue]

    var body: some View {
        MultilineStringListEditor(
            label: label,
            text: stringListBinding($object, key),
            example: example
        )
        GeoCatalogCompletion(
            label: catalogLabel,
            prefix: catalogPrefix,
            catalog: catalog,
            append: appendCatalogValue
        )
    }

    private func appendCatalogValue(_ value: String) {
        let current = stringListBinding($object, key).wrappedValue
        stringListBinding($object, key).wrappedValue = DraftStringListCodec.appendingUnique(value, to: current)
    }
}

private struct GeoCatalogCompletion: View {
    let label: String
    let prefix: String
    let catalog: [String]
    let append: (String) -> Void
    @State private var query = ""
    @State private var selected: String?

    private var results: [String] { geoCatalogMatches(catalog, query: query) }

    var body: some View {
        DisclosureGroup("添加 \(label)") {
            if catalog.isEmpty {
                Label("Geo 规则列表当前不可用；仍可在上方手动输入 \(prefix)规则名。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                TextField("搜索 \(label) 规则", text: $query)
                    .onSubmit { appendSelection() }
                if results.isEmpty {
                    Text("没有匹配项；仍可在上方手动输入。")
                        .foregroundStyle(.secondary)
                } else {
                    List(results, id: \.self, selection: $selected) { name in
                        let presentation = geoCatalogPresentation(name)
                        HStack {
                            Text(presentation.category)
                            if let attribute = presentation.attribute {
                                Text("@\(attribute)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.purple)
                            }
                        }
                        .tag(name)
                    }
                    .frame(minHeight: 120, maxHeight: 180)
                    HStack {
                        Text("显示最多 \(results.count) 项；搜索范围为全部 \(catalog.count) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("添加选择") { appendSelection() }
                            .disabled(selected == nil && results.isEmpty)
                    }
                }
            }
        }
        .onChange(of: query) { _ in selected = results.first }
        .onAppear { selected = results.first }
    }

    private func appendSelection() {
        guard let name = selected ?? results.first else { return }
        append(prefix + name)
    }
}

private struct RuleDecisionSection: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]

    private var selectedRouteID: String { draftString(object, "route") }
    private var selectedDNSProfileID: String { draftString(object, "dns_profile") }

    var body: some View {
        let routes = model.draftItems(for: "routes")
        let dnsProfiles = model.draftItems(for: "dns_profiles")
        Section("决策") {
            Picker("路由", selection: stringBinding($object, "route", required: true)) {
                Text("请选择路由").tag("")
                ForEach(routes) { item in
                    let label = model.draftReferenceLabel(item, in: "routes")
                    Text(item.kind == "selector" ? "出口组 · \(label)" : label).tag(item.identifier)
                }
                if !selectedRouteID.isEmpty,
                   !routes.contains(where: { $0.identifier == selectedRouteID }) {
                    Text("原路由不存在")
                        .foregroundStyle(.red)
                        .tag(selectedRouteID)
                }
            }
            Picker("DNS Profile", selection: stringBinding($object, "dns_profile", required: true)) {
                Text("请选择 DNS Profile").tag("")
                ForEach(dnsProfiles) { item in
                    Text(model.draftReferenceLabel(item, in: "dns_profiles")).tag(item.identifier)
                }
                if !selectedDNSProfileID.isEmpty,
                   !dnsProfiles.contains(where: { $0.identifier == selectedDNSProfileID }) {
                    Text("原 DNS Profile 不存在")
                        .foregroundStyle(.red)
                        .tag(selectedDNSProfileID)
                }
            }
        }
    }
}

private struct DefaultRuleDraftForm: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]

    var body: some View {
        Section("Default") {
            LabeledContent("状态") {
                Label("固定启用 · 始终位于最后", systemImage: "lock.fill")
                    .foregroundStyle(.green)
            }
            TextField("名称", text: stringBinding($object, "name"))
            Text("Default 的身份、状态和顺序固定；只能修改显示名称与决策。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        RuleDecisionSection(model: model, object: $object)
    }
}

private struct RuleDraftForm: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]
    private var missingInbounds: [String] {
        let known = Set(model.draftItems(for: "local_proxies").map(\.identifier))
        return (object["inbound"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !known.contains($0) }
    }
    private var missingRuleSets: [String] {
        let known = Set(model.draftItems(for: "rule_sets").map(\.identifier))
        return (object["rule_set"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !known.contains($0) }
    }

    var body: some View {
        Section("规则") {
            Toggle("启用规则", isOn: boolBinding($object, "enabled"))
            TextField("名称", text: stringBinding($object, "name"))
            LabeledContent("类型", value: "普通规则")
        }

        RuleDecisionSection(model: model, object: $object)

        Section("目标匹配") {
            Toggle("目标使用出口的 AllowedIPs",isOn:boolBinding($object,"allowed_ips"))
            if draftBool(object,"allowed_ips") {
                Text("选择 WireGuard 出口；网段随隧道配置更新。全网段会接管后续流量。请清空手工 IP match。").font(.caption).foregroundStyle(.secondary)
                Text(model.wireGuardAllowedIPs(routeID:draftString(object,"route")).joined(separator:"\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            if model.draftItems(for: "rule_sets").isEmpty {
                LabeledContent("远程规则集", value: "尚未添加远程规则集")
            } else {
                DisclosureGroup("远程规则集（\(draftStringList(object, "rule_set").count) 已选）") {
                    ForEach(model.draftItems(for: "rule_sets")) { item in
                        Toggle(model.draftReferenceLabel(item, in: "rule_sets"), isOn: membershipBinding($object, "rule_set", item.identifier))
                    }
                }
            }
            ForEach(Array(missingRuleSets.enumerated()), id: \.element) { offset, identifier in
                let suffix = missingRuleSets.count > 1 ? " #\(offset + 1)" : ""
                Toggle("已失效的远程规则集\(suffix)（不存在）", isOn: membershipBinding($object, "rule_set", identifier))
                    .foregroundStyle(.red)
            }
            MatchListEditor(
                label: "域名匹配",
                key: "domain_match",
                example: "domain:example.com / geosite:cn / regexp:^api[0-9]{1,3}\\.example\\.com$",
                catalogLabel: "GeoSite",
                catalogPrefix: "geosite:",
                catalog: model.geositeNames,
                object: $object
            )
            MatchListEditor(
                label: "IP 匹配",
                key: "ip_match",
                example: "10.0.0.0/8 / geoip:cn",
                catalogLabel: "GeoIP",
                catalogPrefix: "geoip:",
                catalog: model.geoipNames,
                object: $object
            )
            TextField("目标端口", text: intListBinding($object, "port"), prompt: Text("443, 8443"))
            TextField("目标端口范围", text: stringListBinding($object, "port_range"), prompt: Text("30000:31000"))
        }
        Section("来源匹配") {
            MultilineStringListEditor(
                label: "源 IP CIDR",
                text: stringListBinding($object, "source_ip_cidr"),
                example: "192.168.1.0/24"
            )
            if model.draftItems(for: "local_proxies").isEmpty {
                LabeledContent("本地入口", value: "无")
            } else {
                DisclosureGroup("本地入口") {
                    ForEach(model.draftItems(for: "local_proxies")) { item in
                        Toggle(model.draftReferenceLabel(item, in: "local_proxies"), isOn: membershipBinding($object, "inbound", item.identifier))
                    }
                }
            }
            ForEach(Array(missingInbounds.enumerated()), id: \.element) { offset, identifier in
                let suffix = missingInbounds.count > 1 ? " #\(offset + 1)" : ""
                Toggle("已失效的本地入口\(suffix)（不存在）", isOn: membershipBinding($object, "inbound", identifier))
                    .foregroundStyle(.red)
            }
            let capability = SteerUISpec.contract.platformCapabilities["macos"]
            if capability?.sourceMAC != true {
                Label("源 MAC 地址匹配不可用：\(localizedSourceMACReason(capability?.sourceMACReason))", systemImage: "nosign")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        Section("连接条件") {
            ForEach(SteerUISpec.contract.ruleNetworks) { option in
                Toggle(option.label, isOn: membershipBinding($object, "network", option.value))
            }
            DisclosureGroup("嗅探协议") {
                ForEach(SteerUISpec.contract.ruleProtocols) { option in
                    Toggle(option.label, isOn: membershipBinding($object, "protocol", option.value))
                }
            }
        }
    }
}

private struct RuleSetDraftForm: View {
    @ObservedObject var model: AppModel
    @Binding var object: [String: JSONValue]

    private var selectedDetourID: String { draftString(object, "detour") }
    private var selectedFormat: String {
        let raw = draftString(object, "format")
        return raw.isEmpty ? "binary" : raw
    }
    private var formatBinding: Binding<String> {
        Binding(
            get: { selectedFormat },
            set: { value in
                var copy = object
                copy["format"] = .string(value)
                object = copy
            }
        )
    }

    var body: some View {
        let detourCandidates = model.draftItems(for: "routes").filter { $0.kind != "block" }
        Section("远程规则集") {
            Toggle("启用规则集", isOn: boolBinding($object, "enabled"))
            TextField("名称", text: stringBinding($object, "name"), prompt: Text("如 geosite-openai / Ads"))
            Picker("格式", selection: formatBinding) {
                ForEach(SteerUISpec.contract.ruleSetFormats) { option in
                    Text(option.displayLabel).tag(option.value)
                }
            }
            TextField(
                "规则集 URL",
                text: stringBinding($object, "url", required: true),
                prompt: Text("https://example.com/rules.srs")
            )
            Picker("下载路由", selection: stringBinding($object, "detour")) {
                Text("跟随默认直连").tag("")
                ForEach(detourCandidates) { route in
                    Text(model.draftReferenceLabel(route, in: "routes")).tag(route.identifier)
                }
                if !selectedDetourID.isEmpty,
                   !detourCandidates.contains(where: { $0.identifier == selectedDetourID }) {
                    Text("原下载路由不可用")
                        .foregroundStyle(.red)
                        .tag(selectedDetourID)
                }
            }
            TextField(
                "更新间隔",
                text: stringBinding($object, "update_interval"),
                prompt: Text(SteerUISpec.contract.subscriptionUpdateIntervalDefault)
            )
            Text("支持 sing-box 二进制 (.srs) 与 JSON 源码 (.json) 远程规则集；在分流规则中勾选即可引用。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct SubscriptionScopeControls: View {
    @Binding var scope: SubscriptionScope
    var body: some View {
        Toggle("自动应用节点", isOn: $scope.nodes).toggleStyle(.checkbox)
        Toggle("设为唯一规则来源", isOn: $scope.rules).toggleStyle(.checkbox)
        if !scope.nodes && !scope.rules {
            Text("已暂停同步，保留上次导入的内容。").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SubscriptionDownloadPicker: View {
    @ObservedObject var model: AppModel
    @Binding var selection: String
    let automatic: String

    var body: some View {
        let options = model.subscriptionDownloadOptions
        let auto = options.first { $0.id == automatic }
        let offline = model.downloadBlock(route: selection, automatic: automatic)
        Picker("下载出口", selection: $selection) {
            Text(auto.map { "自动 · " + $0.label } ?? "自动").tag("")
            if !selection.isEmpty && !options.contains(where: { $0.id == selection }) {
                Text("出口不可用").tag(selection)
            }
            Divider()
            ForEach(options) { option in Text(option.label).tag(option.id) }
        }.pickerStyle(.menu)
        if let offline {
            Text(offline + "。可以先保存，出口不可用时不会改走直连。")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(selection.isEmpty && auto == nil
                 ? "连接时按分流规则下载，断开时使用本机网络。内网地址唯一匹配 WireGuard 时优先走该隧道。"
                 : "只影响这条订阅的手动和定时下载，不改变日常分流。指定的出口不可用时会停止下载。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SubscriptionDraftForm: View {
    @Binding var object: [String: JSONValue]
    @ObservedObject var model: AppModel
    @Binding var fileMode: Bool
    @Binding var sourceFile: URL?
    let original: String

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "选择来源文件"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { sourceFile = url }
    }

    private var scope: Binding<SubscriptionScope> {
        Binding(get: { SubscriptionScope(object) }, set: { $0.write(to: &object) })
    }

    var body: some View {
        Section("来源") {
            Toggle("启用来源", isOn: boolBinding($object, "enabled"))
            TextField("名称", text: stringBinding($object, "name"))
            Picker("类型", selection: $fileMode) {
                Text("订阅链接").tag(false)
                Text("本地文件").tag(true)
            }.pickerStyle(.segmented)
            if fileMode {
                LabeledContent("文件") {
                    Text(sourceFile?.lastPathComponent ?? LocalSourceFile.name(original) ?? "未选择文件")
                        .lineLimit(1).truncationMode(.middle)
                    Button("选择文件…") { chooseFile() }
                }
                Text("每次手动同步都会重新读取文件。支持 UTF-8 文本，最大 16 MiB。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                TextField("订阅地址", text: stringBinding($object, "url", required: true), prompt: Text("https://example.com/subscription"))
                SubscriptionDownloadPicker(model: model, selection: stringBinding($object, "download_route"),
                    automatic: model.automaticDownloadID(id: draftString(object, "id"), url: draftString(object, "url")))
                HStack {
                    TextField("更新间隔", text: stringBinding($object, "update_interval"), prompt: Text("留空仅手动更新"))
                    Menu("常用间隔") {
                        Button("仅手动") { object.removeValue(forKey: "update_interval") }
                        ForEach([1, 6, 12, 24], id: \.self) { hours in
                            Button("每 \(hours) 小时") { object["update_interval"] = .string("\(hours)h") }
                        }
                    }.fixedSize()
                }
            }
            Text("支持分享链接列表、Base64、sing-box JSON 和 Mihomo YAML / JSON。Mihomo 仅导入 proxies 节点，不下载 proxy-providers 或导入规则。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section("同步内容") {
            SubscriptionScopeControls(scope: scope)
            if scope.wrappedValue.rules {
                if let currentSource = model.selectedRuleSource, currentSource != draftString(object, "id") {
                    Text("同步成功后将替换原订阅的分流规则、路由、DNS 和 WireGuard。").foregroundStyle(.orange)
                }
                Text(scope.wrappedValue.nodes ? "仅支持 sing-box 完整策略，同时导入节点和分流规则。" : "仅更新规则。需要的节点必须已存在，且配置一致。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !scope.wrappedValue.rules && scope.wrappedValue.nodes {
                Text("只添加节点，保留已有分流规则和出口组。").font(.caption).foregroundStyle(.secondary)
            }
            if !fileMode {
                Text("连接时按间隔更新。仅保存设置不会立即下载。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

func stringBinding(
    _ object: Binding<[String: JSONValue]>,
    _ key: String,
    required: Bool = false
) -> Binding<String> {
    Binding(
        get: { draftString(object.wrappedValue, key) },
        set: { value in
            var copy = object.wrappedValue
            if value.isEmpty && !required {
                copy.removeValue(forKey: key)
            } else {
                copy[key] = .string(value)
            }
            object.wrappedValue = copy
        }
    )
}

func boolBinding(
    _ object: Binding<[String: JSONValue]>,
    _ key: String
) -> Binding<Bool> {
    Binding(
        get: { object.wrappedValue[key]?.boolValue ?? false },
        set: { value in
            var copy = object.wrappedValue
            copy[key] = .bool(value)
            object.wrappedValue = copy
        }
    )
}

func intBinding(
    _ object: Binding<[String: JSONValue]>,
    _ key: String
) -> Binding<Int> {
    Binding(
        get: { Int(object.wrappedValue[key]?.numberValue ?? 0) },
        set: { value in
            var copy = object.wrappedValue
            if value == 0 {
                copy.removeValue(forKey: key)
            } else {
                copy[key] = .number(Double(value))
            }
            object.wrappedValue = copy
        }
    )
}

func stringListBinding(_ object: Binding<[String: JSONValue]>, _ key: String) -> Binding<String> {
    Binding(
        get: { DraftStringListCodec.text(from: draftStringList(object.wrappedValue, key)) },
        set: { raw in
            let values = DraftStringListCodec.values(from: raw).map(JSONValue.string)
            var copy = object.wrappedValue
            if values.isEmpty { copy.removeValue(forKey: key) } else { copy[key] = .array(values) }
            object.wrappedValue = copy
        }
    )
}

private func intListBinding(_ object: Binding<[String: JSONValue]>, _ key: String) -> Binding<String> {
    Binding(
        get: { draftIntList(object.wrappedValue, key).map(String.init).joined(separator: ", ") },
        set: { raw in
            let values = splitIntegerList(raw).compactMap(Int.init).map { JSONValue.number(Double($0)) }
            var copy = object.wrappedValue
            if values.isEmpty { copy.removeValue(forKey: key) } else { copy[key] = .array(values) }
            object.wrappedValue = copy
        }
    )
}

private func membershipBinding(
    _ object: Binding<[String: JSONValue]>,
    _ key: String,
    _ value: String
) -> Binding<Bool> {
    Binding(
        get: { draftStringList(object.wrappedValue, key).contains(value) },
        set: { enabled in
            var values = draftStringList(object.wrappedValue, key)
            if enabled && !values.contains(value) { values.append(value) }
            if !enabled { values.removeAll { $0 == value } }
            var copy = object.wrappedValue
            if values.isEmpty {
                copy.removeValue(forKey: key)
            } else {
                copy[key] = .array(values.map(JSONValue.string))
            }
            object.wrappedValue = copy
        }
    )
}

private func draftString(_ object: [String: JSONValue], _ key: String) -> String {
    object[key]?.stringValue ?? ""
}

private func draftBool(_ object: [String: JSONValue], _ key: String) -> Bool {
    object[key]?.boolValue ?? false
}

private func draftInt(_ object: [String: JSONValue], _ key: String) -> Int {
    Int(object[key]?.numberValue ?? 0)
}

private func draftStringList(_ object: [String: JSONValue], _ key: String) -> [String] {
    object[key]?.arrayValue?.compactMap(\.stringValue) ?? []
}

private func draftIntList(_ object: [String: JSONValue], _ key: String) -> [Int] {
    object[key]?.arrayValue?.compactMap(\.numberValue).map(Int.init) ?? []
}

enum DraftStringListCodec {
    static func text(from values: [String]) -> String {
        values.joined(separator: "\n")
    }

    static func values(from text: String) -> [String] {
        text.components(separatedBy: .newlines).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func appendingUnique(_ value: String, to text: String) -> String {
        var values = values(from: text)
        if !values.contains(value) { values.append(value) }
        return self.text(from: values)
    }
}

private func splitIntegerList(_ raw: String) -> [String] {
    raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}

func localizedSourceMACReason(_ rawReason: String?) -> String {
    guard let rawReason, !rawReason.isEmpty else {
        return "当前平台不支持源 MAC 地址匹配"
    }
    if rawReason.contains("utun") {
        return "macOS 虚拟网卡 (utun) 流量不包含局域网邻居设备的原始 MAC 地址"
    }
    return rawReason
}

func localizedFieldOptionLabel(_ key: String, fallback: String? = nil) -> String {
    if let shared = SteerUISpec.contract.nodeFields.first(where: { $0.key == key })?.zhCN, !shared.isEmpty {
        return shared
    }
    let labels: [String: String] = [
        // Node fields
        "enabled": "启用",
        "selector_autos": "出口组智能切换",
        "name": "名称",
        "server": "服务器",
        "server_port": "服务器端口",
        "domain_strategy": "域名解析策略",
        "uuid": "UUID",
        "username": "用户名",
        "password": "密码",
        "method": "加密方法",
        "plugin": "插件",
        "plugin_options": "插件参数",
        "security": "加密方式",
        "alter_id": "额外 ID",
        "network": "传输网络",
        "packet_encoding": "UDP 数据包编码",
        "flow": "流控模式",
        "transport": "传输类型",
        "transport_path": "传输路径",
        "transport_host": "传输主机名",
        "service_name": "gRPC 服务名称",
        "server_ports": "端口跳跃范围",
        "hop_interval": "端口跳跃间隔",
        "obfs_type": "混淆类型",
        "obfs_password": "混淆密码",
        "up_mbps": "上传 Mbps",
        "down_mbps": "下载 Mbps",
        "version": "协议版本",
        "congestion_control": "拥塞控制",
        "udp_relay_mode": "UDP 中继模式",
        "udp_over_stream": "流式 UDP 中继",
        "zero_rtt_handshake": "0-RTT 握手",
        "heartbeat": "心跳间隔",
        "quic": "启用 QUIC",
        "quic_congestion_control": "QUIC 拥塞控制",
        "insecure_concurrency": "并发连接数",
        "private_key": "私钥",
        "host_key": "主机公钥",
        "host_key_algorithms": "主机密钥算法",
        "executable_path": "可执行文件",
        "extra_args": "额外参数",
        "data_directory": "数据目录",
        "tls_server_name": "TLS 服务器名",
        "alpn": "ALPN",
        "utls_fingerprint": "uTLS 指纹",
        "insecure": "跳过证书验证",
        "reality_public_key": "REALITY 公钥",
        "reality_short_id": "REALITY 短 ID",
        // Route / DNS / LocalProxy / Rule / Subscription / WireGuard / General
        "id": "配置标识",
        "type": "协议类型",
        "kind": "类型",
        "node": "主节点",
        "nodes": "节点列表",
        "udp_node": "UDP 独立节点",
        "udp_nodes": "UDP 节点列表",
        "detour": "前置路由",
        "tunnel": "WireGuard 隧道",
        "protocol": "协议",
        "path": "HTTP 路径",
        "listen": "监听地址",
        "listen_port": "监听端口",
        "route": "路由",
        "dns_profile": "DNS Profile",
        "allowed_ips": "出口 AllowedIPs",
        "rule_set": "远程规则集",
        "domain_match": "域名匹配",
        "ip_match": "IP 匹配",
        "source_ip_cidr": "源 IP CIDR",
        "source_mac_address": "源 MAC 地址",
        "inbound": "本地入口",
        "port": "目标端口",
        "port_range": "目标端口范围",
        "mode": "订阅模式",
        "format": "规则集格式",
        "url": "订阅地址",
        "update_interval": "更新间隔",
        "address": "本机隧道地址",
        "endpoint_strategy": "Endpoint 地址策略",
        "mtu": "MTU",
        "peers": "Peer 列表",
        "access": "远端访问本机",
        "public_key": "公钥",
        "pre_shared_key": "预共享密钥",
        "persistent_keepalive": "Keepalive 间隔",
        "source_subscription": "来源订阅",
        "download_route": "下载出口",
        "source_fingerprint": "来源指纹",
        "pinned_stale": "订阅失效状态",
        "schema_version": "配置格式版本",
        "log_level": "日志级别",
        "dns_cache_capacity": "DNS 缓存容量",
        "dns_cache_persist": "持久化 DNS 缓存",
        "dns_optimistic_cache": "乐观缓存",
        "default_interface": "默认出站接口",
        "infra_domains": "基础服务直连域名",
        "probe_direct": "直连探测地址",
        "probe_proxy": "代理探测地址",
        "speedtest_proxy": "代理测速地址",
        "strategy": "地址策略",
        "bypass.interfaces": "旁路接口",
        "bypass.source_cidrs": "旁路源 CIDR",
        "bypass.dest_cidrs": "旁路目标 CIDR",
        "bypass.ipv6_suffixes": "旁路 IPv6 后缀",
        "bypass.ports": "旁路端口",
        "bypass.proxy_override_ips": "强制代理 IP",
    ]
    return labels[key] ?? fallback ?? "相关配置项"
}

func normalizedObject(_ source: [String: JSONValue], key: String) -> [String: JSONValue] {
    var object = source
    object["id"] = .string(draftString(object, "id").trimmingCharacters(in: .whitespacesAndNewlines))

    let requiredStrings: Set<String>
    switch key {
    case "nodes": requiredStrings = ["id", "type", "server"]
    case "routes": requiredStrings = ["id", "kind"]
    case "dns_profiles": requiredStrings = ["id", "protocol", "server"]
    case "local_proxies": requiredStrings = ["id", "protocol", "listen"]
    case "rules": requiredStrings = ["id", "dns_profile", "route"]
    case "rule_sets": requiredStrings = ["id", "format", "url"]
    case "subscriptions": requiredStrings = ["id", "url"]
    default: requiredStrings = ["id"]
    }

    for field in Array(object.keys) {
        guard let value = object[field] else { continue }
        if value.stringValue?.isEmpty == true && !requiredStrings.contains(field) {
            object.removeValue(forKey: field)
        }
        if value.arrayValue?.isEmpty == true {
            object.removeValue(forKey: field)
        }
    }

    if key == "routes" {
        RouteNodePool.normalizeStoredRouteObject(&object)
    }
    if key == "routes", draftString(object,"kind") != "wireguard" { object.removeValue(forKey:"tunnel") }
    if key == "nodes", draftString(object, "type") == "tor" {
        object.removeValue(forKey: "server")
        object.removeValue(forKey: "server_port")
    }
    if key == "nodes" {
        SteerUISpec.normalizeNodeOptions(&object)
    }
    if key == "dns_profiles" {
        SteerUISpec.normalizeDNSProfile(&object)
    }
    if key == "rule_sets", draftString(object, "format").isEmpty {
        object["format"] = .string("binary")
    }
    if key == "subscriptions", draftString(object, "mode") == "nodes" {
        object.removeValue(forKey: "mode")
    }
    if key == "rules", draftBool(object, "default") {
        for field in RuleDraftPolicy.matchKeys { object.removeValue(forKey: field) }
    }
    return object
}
