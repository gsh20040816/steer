// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UniformTypeIdentifiers
#if canImport(SteerShared)
import SteerShared
#endif

struct DraftActionButtons: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button {
            model.saveDraft()
        } label: {
            Label("保存", systemImage: "square.and.arrow.down")
        }
        .disabled(!model.canSaveDraft)

        Button {
            model.applySaved()
        } label: {
            Label("应用已保存配置", systemImage: "bolt")
        }
        .disabled(!model.canApplySaved)

        Button {
            model.saveAndApplyDraft()
        } label: {
            Label("保存并应用", systemImage: "bolt.fill")
        }
        .disabled(!model.canSaveAndApplyDraft)
    }
}

struct ContentView: View, Equatable {
    let model: AppModel

    static func == (lhs: ContentView, rhs: ContentView) -> Bool {
        lhs.model === rhs.model
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model, navigation: model.navigation)
        } detail: {
            VStack(spacing: 0) {
                OperationErrorBanner(model: model)
                PageView(model: model, navigation: model.navigation)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                PendingChangesInset(model: model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                SubTabToolbarPicker(navigation: model.navigation)
            }
            PrimaryToolbarContent(model: model)
        }
        .modifier(DraftDialogModifier(model: model))
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder
    func noSharedGlass() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

private struct PrimaryToolbarContent: ToolbarContent {
    @ObservedObject var model: AppModel

    @ToolbarContentBuilder
    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            connectionToggle
        }
        .noSharedGlass()

        ToolbarItem(placement: .primaryAction) {
            Button {
                if !model.isBusy { model.refreshStatus() }
            } label: {
                Label {
                    Text(model.isBusy ? "正在处理" : "刷新")
                } icon: {
                    ZStack {
                        if model.isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 16, height: 16)
                }
            }
            .help(model.isBusy ? "正在处理…" : "刷新服务运行状态")
            .accessibilityHint(model.isBusy ? "当前有操作正在进行" : "刷新服务运行状态")
            .disabled(model.pendingDraftAction != nil)
        }
    }

    private var connectionToggle: some View {
        Toggle("Steer", isOn: Binding(
            get: { model.isRunning },
            set: { model.setEnabledAndApply($0) }
        ))
        .toggleStyle(.switch)
        .disabled(!model.canToggleEnabled)
        .help(model.enableToggleHelp)
    }
}

private struct OperationErrorBanner: View {
    @ObservedObject var model: AppModel
    @State private var expanded = false

    private var isLongDetail: Bool {
        model.operationErrorDetail.count > 100 || model.operationErrorDetail.contains("\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.operationErrorDetail.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.operationErrorTitle.isEmpty ? "启动或应用失败" : model.operationErrorTitle)
                            .font(.callout.weight(.semibold))
                        Text(model.operationErrorDetail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(expanded ? 10 : 2)
                            .textSelection(.enabled)
                            .help(model.operationErrorDetail)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        if isLongDetail {
                            Button(expanded ? "收起" : "展开") { expanded.toggle() }
                                .buttonStyle(.borderless)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Menu("前往") {
                            Button("网络与日志") { model.navigateToDestination("diagnostics") }
                            Button("系统组件") { model.navigateToDestination("system") }
                            Divider()
                            Button("复制错误详情") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(model.operationErrorDetail, forType: .string)
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        Button {
                            expanded = false
                            model.dismissOperationError()
                        } label: {
                            Label("关闭错误提示", systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("关闭错误提示")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: model.operationErrorDetail.isEmpty)
        .onChange(of: model.operationErrorDetail) { _ in expanded = false }
        .onChange(of: model.runtime.generationID) { _ in TelemetryMonitor.shared.invalidateDelays() }
    }
}

private struct PendingChangesInset: View {
    @ObservedObject var model: AppModel

    private var showPendingBar: Bool {
        model.hasInitializedDraft && (
            model.isDirty
            || (model.isRunning && model.overviewLifecycle.pendingApply)
            || model.draftSyntaxError != nil
            || (model.validation?.ok == false)
        )
    }

    var body: some View {
        if showPendingBar {
            PendingChangesBar(model: model)
        }
    }
}

private struct DraftDialogModifier: ViewModifier {
    @ObservedObject var model: AppModel

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                model.draftGuardTitle,
                isPresented: Binding(
                    get: {
                        model.pendingDraftAction != nil && model.pendingDraftAction != .terminate
                    },
                    set: { isPresented in
                        guard !isPresented else { return }
                        DispatchQueue.main.async {
                            if model.pendingDraftAction != nil {
                                model.resolveDraftGuard(.cancel)
                            }
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("保存") { model.resolveDraftGuard(.save) }
                    .disabled(!model.canSaveForPendingDraftAction)
                Button("丢弃", role: .destructive) { model.resolveDraftGuard(.discard) }
                Button("取消", role: .cancel) { model.resolveDraftGuard(.cancel) }
            } message: {
                Text(model.draftGuardExplanation)
            }
            .alert(
                "配置冲突",
                isPresented: Binding(
                    get: { model.revisionConflict != nil },
                    set: { _ in }
                )
            ) {
                Button("重新载入服务器配置", role: .destructive) {
                    model.reloadSavedAfterRevisionConflict()
                }
                Button("保留本地工作副本", role: .cancel) {
                    model.keepLocalDraftAfterRevisionConflict()
                }
                Button("覆盖服务器配置", role: .destructive) {
                    model.overwriteAfterRevisionConflict()
                }
            } message: {
                Text(model.revisionConflictExplanation)
            }
            .sheet(item: Binding(
                get: { model.pendingSubscriptionImport },
                set: { model.pendingSubscriptionImport = $0 }
            )) { request in
                IncomingSubscriptionImportSheet(model: model, request: request)
            }
    }
}

private struct IncomingSubscriptionImportSheet: View {
    @ObservedObject var model: AppModel
    let request: IncomingSubscriptionImport

    @State private var name: String
    @State private var scope: SubscriptionScope
    @State private var updateExisting: Bool
    @State private var downloadRoute: String

    init(model: AppModel, request: IncomingSubscriptionImport) {
        self.model = model
        self.request = request
        let initialName = request.matchedExistingName ?? request.suggestedName
        _name = State(initialValue: initialName)
        let owner = model.selectedRuleSource
        let existing = model.draftItems(for: "subscriptions").first { $0.identifier == request.matchedExistingID }
        _downloadRoute = State(initialValue: existing.map(model.subscriptionDownloadID) ?? "")
        let previous = existing.map(model.subscriptionScope)
        let useRules = request.mode == "policy" && (owner == nil || owner == request.matchedExistingID)
        _scope = State(initialValue: SubscriptionScope(
            nodes: previous?.nodes ?? true,
            rules: useRules && (existing?.kind != "policy" || previous?.rules == true)
        ))
        _updateExisting = State(initialValue: request.matchedExistingID != nil)
    }

    private var automaticDownload: String {
        model.automaticDownloadID(id: updateExisting ? request.matchedExistingID : nil, url: request.url)
    }

    private var canAutoSaveAndSync: Bool {
        !model.isDirty && model.systemComponentsInstalled && !model.savedRevision.isEmpty && !model.isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Label("导入订阅到 Steer", systemImage: "square.and.arrow.down.on.square")
                    .font(.title3.weight(.semibold))
                Text("请确认来自外部链接（\(request.host)）的订阅信息。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                if let existingName = request.matchedExistingName {
                    Picker("导入方式", selection: $updateExisting) {
                        Text("更新现有订阅「\(existingName)」").tag(true)
                        Text("新建独立订阅").tag(false)
                    }
                    .pickerStyle(.radioGroup)
                    .onChange(of: updateExisting) { useExisting in
                        if !useExisting {
                            downloadRoute = ""
                            scope = SubscriptionScope(nodes: true, rules: request.mode == "policy" && model.selectedRuleSource == nil)
                        } else if let item = model.draftItems(for: "subscriptions").first(where: { $0.identifier == request.matchedExistingID }) {
                            downloadRoute = model.subscriptionDownloadID(item)
                            scope = model.subscriptionScope(item)
                            scope.rules = request.mode == "policy" && (scope.rules || (item.kind != "policy" && model.selectedRuleSource == nil))
                        }
                        if !useExisting && name == existingName {
                            name = request.suggestedName
                        } else if useExisting {
                            name = existingName
                        }
                    }
                }

                TextField("订阅名称", text: $name)

                SubscriptionDownloadPicker(model: model, selection: $downloadRoute, automatic: automaticDownload)
                SubscriptionScopeControls(scope: $scope)
                if scope.rules, let current = model.selectedRuleSource,
                   !updateExisting || current != request.matchedExistingID {
                    Text("同步成功后将替换原订阅的分流规则、路由、DNS 与 WireGuard。")
                        .foregroundStyle(.orange).font(.caption)
                }

                LabeledContent("订阅地址") {
                    Text(request.url)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .multilineTextAlignment(.trailing)
                }
            }
            .formStyle(.grouped)

            if model.isDirty {
                Label("当前工作副本已有未保存修改；为避免误保存其他改动，此次仅写入工作副本。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if scope.rules {
                Label("规则来自完整策略链接。只同步规则时需要已有的配套节点。", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("取消", role: .cancel) {
                    model.pendingSubscriptionImport = nil
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if canAutoSaveAndSync {
                    Button("仅写入工作副本") {
                        model.confirmIncomingSubscriptionImport(
                            request: request,
                            name: name,
                            mode: scope.rules ? "policy" : "nodes",
                            replaceExistingID: updateExisting ? request.matchedExistingID : nil,
                            saveAndSyncImmediately: false, applyNodes: scope.nodes, downloadRoute: downloadRoute
                        )
                    }
                    Button("导入并立即同步") {
                        model.confirmIncomingSubscriptionImport(
                            request: request,
                            name: name,
                            mode: scope.rules ? "policy" : "nodes",
                            replaceExistingID: updateExisting ? request.matchedExistingID : nil,
                            saveAndSyncImmediately: true, applyNodes: scope.nodes, downloadRoute: downloadRoute
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled((!scope.nodes && !scope.rules) || model.downloadBlock(route: downloadRoute, automatic: automaticDownload) != nil)
                } else {
                    Button("写入工作副本") {
                        model.confirmIncomingSubscriptionImport(
                            request: request,
                            name: name,
                            mode: scope.rules ? "policy" : "nodes",
                            replaceExistingID: updateExisting ? request.matchedExistingID : nil,
                            saveAndSyncImmediately: false, applyNodes: scope.nodes, downloadRoute: downloadRoute
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canEditDraft)
                }
            }
        }
        .padding(20)
        .frame(width: 540).frame(minHeight: 520)
    }
}

private struct GlassSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 14

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(.separator.opacity(0.6), lineWidth: 0.5)
                )
        }
    }
}

private struct PendingChangesBar: View {
    @ObservedObject var model: AppModel
    @State private var showDiffSheet = false
    @State private var confirmDiscard = false

    private var hasValidationError: Bool {
        model.draftSyntaxError == nil && model.validation?.ok == false
    }

    private var hasError: Bool {
        model.draftSyntaxError != nil || hasValidationError
    }

    private var summary: String {
        if model.draftSyntaxError != nil { return "配置存在格式错误，请修正后保存" }
        if let v = model.validation, !v.ok { return "配置有 \(v.errors.count) 个校验错误" }
        if model.isDirty { return model.isRunning ? "有未生效的修改" : "有未保存的修改" }
        return "配置已保存，尚未在当前连接中生效"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: hasError ? "exclamationmark.triangle.fill" : "circle.inset.filled")
                .foregroundStyle(hasError ? .orange : .accentColor)
            Text(summary)
                .font(.callout)
            Spacer()
            if model.isDirty {
                Button("放弃") { confirmDiscard = true }
                    .disabled(model.isBusy)
            }
            if model.draftSyntaxError != nil {
                Button("前往修正") {
                    model.navigation.selectedPage = .core
                    model.navigation.coreSubTab = .raw
                }
                .buttonStyle(.borderedProminent)
            } else if hasValidationError {
                Button("重新校验") { model.validate() }
                    .disabled(model.isBusy)
                Button("查看错误") {
                    model.navigation.selectedPage = .diagnostics
                    model.navigation.diagnosticsSubTab = .network
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("变更详情") {
                    model.refreshPendingDiffNow()
                    showDiffSheet = true
                }
                .disabled(model.isBusy)
                if model.canSaveDraft, let id = model.subscriptionSyncTarget,
                   let source = model.draftItems(for: "subscriptions").first(where: { $0.identifier == id }) {
                    Button("仅保存") { model.saveDraft() }
                        .disabled(model.isBusy)
                    Button("保存并同步") { model.saveAndSyncSubscription() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy)
                        .help("只下载「\(source.title)」的所选内容，已断开时不会自动连接")
                } else if model.isDirty {
                    if model.isRunning {
                        Button("仅保存") { model.saveDraft() }
                            .disabled(!model.canSaveDraft)
                            .help("仅保存到磁盘，暂不重载当前连接")
                        Button("应用更改") { model.saveAndApplyDraft() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canSaveAndApplyDraft)
                            .help(model.pendingDiffTooltip)
                    } else {
                        Button("保存") { model.saveDraft() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canSaveDraft)
                            .help("保存修改，下次开启 Steer 时生效")
                    }
                } else if model.isRunning && model.canApplySaved {
                    Button("重新加载") { model.applySaved() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy)
                        .help(model.pendingDiffTooltip)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .modifier(GlassSurfaceModifier(cornerRadius: 14))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .onAppear { model.schedulePendingDiffRefresh() }
        .onChange(of: model.rawJSON) { _ in model.schedulePendingDiffRefresh() }
        .onChange(of: model.isRunning) { _ in model.schedulePendingDiffRefresh() }
        .onChange(of: model.overviewLifecycle.pendingApply) { _ in model.schedulePendingDiffRefresh() }
        .confirmationDialog("放弃未保存的配置修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { model.discardDraftChanges() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前未保存的编辑将被丢弃，并恢复到上次已保存的配置。")
        }
        .sheet(isPresented: $showDiffSheet) {
            PendingDiffSheet(model: model)
        }
    }
}

private struct PendingDiffSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("配置变更预览", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                Spacer()
                if model.isLoadingDiff {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !model.pendingDiffError.isEmpty {
                Label(model.pendingDiffError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            } else if let diff = model.pendingDiff {
                HStack(spacing: 8) {
                    if !diff.hasChanges {
                        Label(model.isRunning ? "当前配置与运行状态一致" : "当前修改与已保存配置一致", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if !model.isRunning {
                        Label("当前未连接，保存后将在下次启动时生效", systemImage: "tray.and.arrow.down.fill")
                            .foregroundStyle(.secondary)
                    } else if diff.willRestart {
                        Label("应用将重载 sing-box 核心", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                    } else {
                        Label("仅元数据变化，将无重启热切换", systemImage: "bolt.fill")
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    if diff.hasChanges {
                        Text("共 \(diff.changes.count) 处变更")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout.weight(.medium))

                if diff.changes.isEmpty {
                    Text("没有检测到配置差异。")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    List(diff.changes) { item in
                        HStack(alignment: .top, spacing: 10) {
                            Text(item.actionLabel)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(diffBadgeColor(item.action).opacity(0.15))
                                .foregroundStyle(diffBadgeColor(item.action))
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.sectionLabel)\(item.name.map { " · \($0)" } ?? "")")
                                    .font(.callout.weight(.medium))
                                if !item.fields.isEmpty {
                                    Text("变更字段：\(item.fieldsSummary)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.inset)
                }
            } else {
                Text("正在对比配置差异…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }

            HStack {
                Button("刷新差异") { model.refreshPendingDiffNow() }
                    .disabled(model.isLoadingDiff)
                Spacer()
                Button("关闭") { dismiss() }
                if !model.isRunning && model.canSaveDraft {
                    Button("保存") {
                        dismiss()
                        model.saveDraft()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                } else if model.isRunning && model.canSaveAndApplyDraft {
                    Button("应用更改") {
                        dismiss()
                        model.saveAndApplyDraft()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                } else if model.isRunning && model.canApplySaved && model.overviewLifecycle.pendingApply {
                    Button("重新加载") {
                        dismiss()
                        model.applySaved()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 500, minHeight: 340)
    }

    private func diffBadgeColor(_ action: String) -> Color {
        switch action {
        case "added": return .green
        case "removed": return .red
        case "reordered": return .purple
        default: return .blue
        }
    }
}

private struct SubTabToolbarPicker: View {
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        switch navigation.selectedPage {
        case .rules:
            HStack(spacing: 10) {
                if navigation.rulesSubTab != .flow {
                    Button { navigation.rulesSubTab = .flow } label: {
                        Label("返回分流图", systemImage: "chevron.left")
                    }.labelStyle(.titleAndIcon)
                }
                Menu("规则设置") {
                    Button("编辑规则") { navigation.rulesSubTab = .rules }
                    Button("远程规则集") { navigation.rulesSubTab = .ruleSets }
                    Divider()
                    Button("DNS 设置…") {
                        navigation.dnsSubTab = .flow
                        navigation.selectedPage = .dns
                    }
                    Button("测速地址与直连域名…") {
                        navigation.coreSubTab = .general
                        navigation.selectedPage = .core
                    }
                }
                Menu("管理出口") {
                    Button("出口与分组") { navigation.rulesSubTab = .routes }
                    Button("节点库") { navigation.rulesSubTab = .nodes }
                    Button("WireGuard") { navigation.rulesSubTab = .wireguard }
                }
            }
        case .diagnostics:
            Picker("连接与诊断", selection: $navigation.diagnosticsSubTab) {
                ForEach(DiagnosticsSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .dns:
            Picker("DNS", selection: $navigation.dnsSubTab) {
                ForEach(DNSSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .core:
            Picker("内核配置", selection: $navigation.coreSubTab) {
                ForEach(CoreSubTab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .settings:
            Picker("网络与设置", selection: $navigation.settingsSubTab) {
                ForEach(SettingsSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .overview, .subscriptions:
            EmptyView()
        }
    }
}

private struct SidebarView: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        List(selection: Binding<AppPage?>(
            get: { navigation.selectedPage },
            set: { page in
                guard let page else { return }
                navigation.selectSidebarPage(page)
            }
        )) {
            ForEach(AppPage.allCases) { page in
                HStack {
                    Label(page.navigationLabel, systemImage: page.systemImage)
                    Spacer()
                    SidebarPageBadge(model: model, page: page)
                }
                .tag(page)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Steer")
        .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 250)
        .safeAreaInset(edge: .bottom) {
            SidebarStatusFooter(model: model)
        }
    }
}

@ViewBuilder
private func SidebarPageBadge(model: AppModel, page: AppPage) -> some View {
    switch page {
    case .subscriptions, .rules, .dns:
        SidebarDraftCountBadge(model: model, page: page)
    case .diagnostics:
        SidebarConnectionsBadge()
    case .overview, .settings, .core:
        EmptyView()
    }
}

private struct SidebarDraftCountBadge: View {
    @ObservedObject var model: AppModel
    let page: AppPage

    private var badge: Int {
        switch page {
        case .subscriptions: return model.itemCount(for: "subscriptions")
        case .rules: return model.itemCount(for: "rules")
        case .dns: return model.itemCount(for: "dns_profiles")
        default: return 0
        }
    }

    var body: some View {
        if badge > 0 {
            Text(badge, format: .number)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct SidebarConnectionsBadge: View {
    @ObservedObject private var monitor = TelemetryMonitor.shared

    var body: some View {
        if monitor.available, !monitor.connections.isEmpty {
            Text(monitor.connections.count, format: .number)
                .help("活跃连接数")
                .accessibilityLabel("\(monitor.connections.count) 条活跃连接")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct SidebarStatusFooter: View {
    @ObservedObject var model: AppModel

    private var statusColor: Color {
        if model.runtimeHasProblem { return .orange }
        return model.isRunning ? .green : .secondary
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.runtimeStatusText)
                    .font(.caption.weight(.medium))
                if model.isDirty {
                    Text("有未保存修改")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

struct PageView: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        Group {
            switch navigation.selectedPage {
            case .overview:
                OverviewView(model: model)
            case .subscriptions:
                DraftCollectionView(model: model, descriptor: .subscriptions)
                    .task {
                        while !Task.isCancelled {
                            await model.refreshSubscriptionPage()
                            try? await Task.sleep(nanoseconds: 30_000_000_000)
                        }
                    }
            case .rules:
                RoutingPage(model: model, navigation: navigation)
            case .diagnostics:
                DiagnosticsPage(model: model, navigation: navigation)
            case .dns:
                switch navigation.dnsSubTab {
                case .flow: DNSFlowView(model: model, navigation: navigation)
                case .profiles: DraftCollectionView(model: model, descriptor: .dns)
                case .bootstrap: ConfigurationFormView(model: model, section: .dns)
                case .hosts: DNSHostMappingsView(model: model)
                }
            case .core:
                switch navigation.coreSubTab {
                case .general: ConfigurationFormView(model: model)
                case .proxies: DraftCollectionView(model: model, descriptor: .proxies)
                case .raw: ConfigurationView(model: model)
                }
            case .settings:
                switch navigation.settingsSubTab {
                case .autoConnect: OnDemandSettingsView(model: model)
                case .ip: IPSettingsView()
                case .system: SystemView(model: model)
                }
            }
        }
        .navigationTitle(navigation.selectedPage.navigationLabel)
    }
}

private struct LazyTabHost<Tab: Hashable, Content: View>: View {
    let activeTab: Tab
    let allTabs: [Tab]
    @ViewBuilder let content: (Tab) -> Content
    @State private var mountedTabs: Set<Tab> = []

    var body: some View {
        ZStack {
            ForEach(allTabs, id: \.self) { tab in
                if tab == activeTab || mountedTabs.contains(tab) {
                    let isActive = tab == activeTab
                    content(tab)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .disabled(!isActive)
                        .accessibilityHidden(!isActive)
                        .zIndex(isActive ? 1 : 0)
                }
            }
        }
        .onAppear {
            mountedTabs.insert(activeTab)
        }
        .onChange(of: activeTab) { newTab in
            mountedTabs.insert(newTab)
        }
    }
}

private struct RoutingPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        switch navigation.rulesSubTab {
        case .flow:
            RoutingFlowView(model: model, monitor: .shared, focus: $navigation.flowFocus)
                .onAppear {
                    TelemetryMonitor.shared.start()
                    model.refreshSubscriptionNodes()
                }
        case .routes:
            DraftCollectionView(model: model, descriptor: .routes)
        case .nodes:
            DraftCollectionView(model: model, descriptor: .nodes)
                .onAppear { model.refreshSubscriptionNodes() }
        case .wireguard:
            WireGuardPage(model: model)
        case .rules:
            DraftCollectionView(model: model, descriptor: .rules)
        case .ruleSets:
            DraftCollectionView(model: model, descriptor: .ruleSets)
        }
    }
}

private struct DiagnosticsPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        LazyTabHost(activeTab: navigation.diagnosticsSubTab, allTabs: DiagnosticsSubTab.allCases) { tab in
            switch tab {
            case .connections:
                LiveConnectionsView(monitor: .shared, model: model, isActive: navigation.diagnosticsSubTab == .connections)
            case .domain:
                DomainDiagnosisView(model: model, isActive: navigation.diagnosticsSubTab == .domain)
                    .id(navigation.domainLaunchID)
            case .network:
                DiagnosticsView(model: model)
            }
        }
    }
}

struct OverviewView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var monitor: TelemetryMonitor = .shared
    @ObservedObject var pins: OverviewPins = .shared
    @ObservedObject private var onDemand = OnDemandStore.shared
    @State private var managingSmartSwitch: SelectorAutoManagerTarget?

    private var live: Bool { model.isRunning && monitor.available }
    private var hasProblem: Bool { model.runtimeHasProblem }

    private var visibleFailedApplyError: String? {
        guard model.operationErrorDetail.isEmpty,
              !model.runtime.healthy,
              let record = model.runtime.lastApply,
              !record.result.ok,
              model.dismissedFailedApplySequence != record.sequence,
              let errorText = record.result.error?.trimmingCharacters(in: .whitespacesAndNewlines),
              !errorText.isEmpty else { return nil }
        return errorText
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                status
                if onDemand.settings.enabled && onDemand.pausedByManualDisconnect {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Image(systemName: "pause.circle.fill")
                                .foregroundStyle(.orange)
                            Text("自动启停因手动切换已暂停")
                                .font(.callout)
                            Spacer()
                            Button("查看规则") { model.navigateToDestination("auto_connect") }
                                .buttonStyle(.link)
                                .font(.callout)
                            Button("恢复自动启停") {
                                Task { await onDemand.resumeAfterManualDisconnect() }
                            }
                            .controlSize(.small)
                            .disabled(onDemand.isApplying || model.isBusy || !model.systemComponentsInstalled)
                        }
                        if let error = onDemand.errorMessage {
                            Label(error, systemImage: "xmark.octagon.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                let failedError = visibleFailedApplyError
                let hasValidationIssues = model.validation.map { !$0.errors.isEmpty || !$0.warningGroups.isEmpty } ?? false
                if failedError != nil || hasValidationIssues {
                    reminders(validation: model.validation, failedApplyError: failedError)
                }
                shortcuts
                if live {
                    GroupBox {
                        TelemetryOverviewCard(monitor: monitor).padding(5)
                    } label: {
                        Label("实时流量", systemImage: "waveform.path.ecg").font(.headline)
                    }
                }
                Divider()
                HStack(spacing: 14) {
                    if model.runtime.lastApply != nil {
                        Text(safeLastApplySummary)
                            .foregroundStyle(model.runtime.lastApply?.result.ok == false ? Color.orange : Color.secondary)
                        Text(localizedLastApplyTime).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("配置详情") { model.navigateToDestination("configuration") }
                    Button("自动启停") { model.navigateToDestination("auto_connect") }
                    Button("网络与日志") { model.navigateToDestination("diagnostics") }
                    Button("系统组件") { model.navigateToDestination("system") }
                }.font(.callout).buttonStyle(.link)
            }.padding(22)
        }
        .onAppear {
            monitor.start()
            model.refreshNextExits()
            model.validateCleanInitialDraftIfNeeded()
        }
        .sheet(item: $managingSmartSwitch) { target in
            SelectorAutoManagerSheet(model: model, routeID: target.routeID, udp: target.udp, title: target.title)
        }
    }

    private var status: some View {
        HStack(spacing: 12) {
            Image(systemName: hasProblem ? "exclamationmark.triangle.fill" : (model.isRunning ? "checkmark.circle.fill" : "pause.circle"))
                .font(.system(size: 28))
                .foregroundStyle(hasProblem ? Color.orange : (model.isRunning ? .green : .secondary))
            VStack(alignment: .leading, spacing: 4) {
                Text(hasProblem ? "Steer 状态异常" : (model.isRunning ? "Steer 已连接" : "Steer 未连接"))
                    .font(.title2.weight(.semibold))
                Text(statusHint).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if live {
                Button {
                    model.navigateToDestination("connections")
                } label: {
                    HStack(spacing: 6) {
                        Text("\(monitor.connections.count)").font(.title3.weight(.semibold).monospacedDigit())
                        Text("条活跃连接")
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }.buttonStyle(.link)
            }
        }
    }

    private var statusHint: String {
        if let problem = model.componentProblem { return problem.detail }
        if hasProblem { return "服务运行异常，请检查网络状态或日志。" }
        if model.draftSyntaxError != nil { return "工作副本有语法错误，已暂停切换。" }
        if model.isDirty { return "正在查看未保存的修改，已暂停切换。" }
        if !model.isRunning {
            if !model.canPreselect { return "连接或配置状态尚未就绪，暂时无法预选。" }
            return "点选出口，在下次连接时生效。未预选的组会沿用上次选择或配置默认值。"
        }
        if model.overviewLifecycle.pendingApply { return "配置待应用，已暂停切换。" }
        if !monitor.available { return "正在读取运行中的出口和流量…" }
        return "切换出口只影响新连接。"
    }

    // Keep an unpinned request visible until consumed or explicitly cancelled.
    // On a fresh install offer a few groups immediately, without auto-pinning.
    private func overviewRows(_ groups: [RoutingGraph.Group]) -> [OverviewPin] {
        var rows = pins.items
        if rows.isEmpty {
            rows = groups.filter(\.canPin).prefix(3).map { OverviewPin(id: $0.pinKey, label: $0.title) }
        }
        if !model.isRunning {
            for request in model.nextExits where !rows.contains(where: { $0.id == request.id }) {
                let name = groups.first { $0.pinKey == request.id }?.title ?? request.id.route
                rows.append(OverviewPin(id: request.id, label: name))
            }
        }
        return rows
    }

    private var shortcuts: some View {
        let groups = model.routingGraph.groups
        let available = groups.filter { $0.canPin && !pins.contains($0.pinKey) }
        let rows = overviewRows(groups)
        return GroupBox {
            VStack(spacing: 0) {
                if !model.isRunning, let error = model.nextExitError {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Spacer()
                        if model.unreadableNextExits {
                            Button("清除预选") { model.clearUnreadablePreselections() }
                                .disabled(!model.canCancelPreselection)
                        } else {
                            Button("刷新") { model.refreshNextExits() }
                        }
                    }.font(.callout).padding(.vertical, 8)
                }
                if rows.isEmpty {
                    Text("当前配置没有可切换的出口组。").foregroundStyle(.secondary).padding(.vertical, 16)
                } else if pins.items.isEmpty {
                    Text("点图钉固定常用组。待生效的预选会一直显示在这里。")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                }
                ForEach(rows) { pin in
                    if pin.id != rows.first?.id { Divider() }
                    let matched = groups.first { $0.pinKey == pin.id }
                    let request = model.nextExits.first { $0.id == pin.id }
                    HStack(spacing: 14) {
                        if let group = matched {
                            PinnedGroupRow(model: model, monitor: monitor, group: group)
                        } else {
                            Label(pin.label, systemImage: "pin.slash").lineLimit(1)
                            Spacer()
                            Text("当前配置中未找到此组").font(.callout).foregroundStyle(.secondary)
                        }
                        if matched == nil, !model.isRunning, let request {
                            CancelPreselection(model: model, request: request, title: pin.label)
                        }
                        if pins.contains(pin.id) {
                            pinActions(pin, group: matched)
                        } else if let group = matched, group.canPin {
                            Button { pins.toggle(group) } label: { Image(systemName: "pin") }
                                .buttonStyle(.borderless)
                                .help("固定到概览").accessibilityLabel("固定到概览 · " + group.title)
                        }
                    }.padding(.vertical, 12)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
        } label: {
            HStack(spacing: 10) {
                Label("常用出口", systemImage: "pin.fill").font(.headline)
                Spacer()
                if !available.isEmpty {
                    Menu {
                        ForEach(available) { group in
                            Button(group.title) { pins.toggle(group) }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("添加常用出口")
                    .accessibilityLabel("添加常用出口")
                }
                Button("在分流图中查看") { model.navigateToDestination("flow") }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
    }

    private func pinActions(_ pin: OverviewPin, group: RoutingGraph.Group?) -> some View {
        Menu {
            if let group, group.smartSwitchEligible, model.canEditDraft {
                let count = model.selectorAutos(for: group.pinKey.route, udp: group.pinKey.udp).count
                Button(count > 0 ? "管理智能切换策略 (\(count))…" : "配置智能切换…") {
                    managingSmartSwitch = SelectorAutoManagerTarget(id: group.pinKey.route, udp: group.pinKey.udp, title: group.title)
                }
                Divider()
            }
            if pins.items.count > 1 {
                Button("上移") { pins.move(pin.id, by: -1) }.disabled(pin.id == pins.items.first?.id)
                Button("下移") { pins.move(pin.id, by: 1) }.disabled(pin.id == pins.items.last?.id)
                Divider()
            }
            Button(model.nextExits.contains(where: { $0.id == pin.id }) ? "取消固定，保留预选" : "取消固定") { pins.remove(pin.id) }
        } label: {
            Image(systemName: "ellipsis.circle").font(.body)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("配置智能切换、调整顺序或从概览移除").accessibilityLabel("管理常用出口 · " + pin.label)
    }

    private func reminders(validation: ValidationResult?, failedApplyError: String?) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let failedApplyError {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Label("上次应用失败", systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                            .fixedSize()
                        Text(failedApplyError)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                            .help(failedApplyError)
                        Spacer(minLength: 8)
                        Button("查看日志") { model.navigateToDestination("diagnostics") }.controlSize(.small)
                    }
                }
                if let first = validation?.errors.first, let validation {
                    if failedApplyError != nil { Divider() }
                    HStack {
                        Label("\(validation.errors.count) 个配置错误", systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                        Spacer()
                        Button("查看错误") { model.focusValidationIssue(first) }.controlSize(.small)
                    }
                }
                ForEach(validation?.warningGroups ?? []) { group in
                    HStack {
                        Text(warningGroupLabel(group)).font(.callout.weight(.medium))
                        Text("\(group.count) 处涉及\(warningGroupScope(group))").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if let dest = group.destination {
                            Button("查看") { model.navigateToDestination(dest) }.controlSize(.small)
                        }
                    }
                }
            }.padding(5)
        } label: {
            Label("配置提醒", systemImage: "exclamationmark.triangle").font(.headline)
        }
    }

    private var safeLastApplySummary: String {
        guard let result = model.runtime.lastApply?.result else { return "尚无应用记录" }
        if result.ok { return "上次应用成功" }
        if result.activated == true { return "运行配置已变更但应用未完成" }
        return "上次应用失败"
    }

    private var localizedLastApplyTime: String {
        guard let record = model.runtime.lastApply, let date = record.appliedAt else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func warningGroupLabel(_ group: ValidationWarningGroup) -> String {
        if group.code == "INSECURE_TLS", group.objectType == "dns_profile" { return "DNS 证书校验已关闭" }
        if group.code == "INSECURE_TLS" { return "TLS 证书校验已关闭" }
        if group.code == "SUBSCRIPTION_NODE_STALE" { return "订阅已不再提供此节点" }
        return group.summary
    }

    private func warningGroupScope(_ group: ValidationWarningGroup) -> String {
        ["node": "节点", "route": "路由", "dns_profile": "DNS", "local_proxy": "本地代理", "rule_set": "远程规则集", "rule": "规则"][group.objectType] ?? "配置项"
    }
}

private struct CancelPreselection: View {
    @ObservedObject var model: AppModel
    let request: NextExit
    let title: String

    var body: some View {
        Button("取消预选") { model.cancelPreselection(request) }
            .buttonStyle(.link).controlSize(.small).fixedSize()
            .disabled(!model.canCancelPreselection)
            .accessibilityLabel("取消预选 · " + title)
            .help("恢复沿用上次选择或配置默认值")
    }
}

private struct PinnedGroupRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var monitor: TelemetryMonitor
    let group: RoutingGraph.Group

    private var selected: String? {
        model.isRunning ? group.displayedChoice(model, monitor) : group.preselected(model)
    }
    private var choice: RoutingGraph.Choice? { group.choices.first { $0.id == selected } }

    private func title(_ item: RoutingGraph.Choice) -> String {
        item.site?.name ?? item.title
    }

    private var caption: String {
        if !group.enabled { return "出口组不可用" }
        if model.isRunning && monitor.pendingSelections.contains(group.id) { return "正在切换…" }
        if group.selector == nil { return "当前仅有一个出口" }
        if !model.isRunning {
            if let choice { return "下次连接 · " + title(choice) }
            if model.isDirty { return "有未保存的修改" }
            if model.nextExits.contains(where: { $0.id == group.pinKey }) { return "预选已失效，请重新选择" }
            let initial = group.choices.first { $0.id == group.defaultTag }
            return "配置默认 · " + (initial.map(title) ?? "未指定")
        }
        guard let choice else { return "未确认当前出口" }
        if choice.smartSwitch, let tag = monitor.proxies[choice.id]?.now,
           let actual = group.choices.first(where: { $0.id == tag && !$0.smartSwitch }) {
            let status = monitor.smartSwitches.values.first { $0.autoTag == choice.id }
            let actualLabel: String = {
                if actual.automatic, let nestedTag = monitor.proxies[actual.id]?.now,
                   let nested = group.choices.first(where: { $0.id == nestedTag && !$0.isVirtual }) {
                    return "\(actual.title) → \(nested.title)"
                }
                return actual.title
            }()
            let suffix: String = {
                guard let status else { return "" }
                if !status.error.isEmpty { return "（探测异常）" }
                if !status.matchedRule.isEmpty { return " · " + status.matchedRule }
                return ""
            }()
            return "\(choice.title) → \(actualLabel)\(suffix)"
        }
        if choice.automatic, let tag = monitor.proxies[choice.id]?.now,
           let actual = group.choices.first(where: { $0.id == tag && !$0.isVirtual }) {
            return "自动选优 → " + actual.title
        }
        if let child = choice.child, let nested = model.routingGraph.groups.first(where: { $0.id == child }),
           let tag = nested.displayedChoice(model, monitor), let picked = nested.choices.first(where: { $0.id == tag }) {
            return "组内选择 · " + title(picked)
        }
        return "\(group.ruleIDs.count) 条规则" + (choice.tunnel ? " · WireGuard" : "")
    }

    var body: some View {
        let offline = !model.isRunning
        let canSelect = group.canChoose(model, monitor)
        let failure = model.isRunning ? monitor.selectionErrors[group.id] : nil
        HStack(spacing: 12) {
            Button {
                model.navigation.flowFocus = .group(group.id)
                model.navigateToDestination("flow")
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(group.title).font(.body.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(failure ?? caption).font(.caption).lineLimit(2)
                        .foregroundStyle(failure != nil || !group.enabled ? Color.orange : (offline && selected != nil ? Color.accentColor : Color.secondary))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("在分流图中查看「\(group.title)」和相关规则")
            Spacer(minLength: 0)
            if offline, let request = model.nextExits.first(where: { $0.id == group.pinKey }) {
                CancelPreselection(model: model, request: request, title: group.title)
            }
            if let choice, model.isRunning, !choice.tunnel,
               let tag: String = {
                   if choice.smartSwitch {
                       let first = monitor.proxies[choice.id]?.now
                       if let first, first == group.id + "-auto" { return monitor.proxies[first]?.now }
                       return first
                   }
                   return choice.automatic ? monitor.proxies[choice.id]?.now : choice.id
               }(),
               let delay = monitor.delayMS(for: tag) {
                Text("\(delay) ms").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if group.selector == nil {
                Text(group.choices.first.map(title) ?? "不可用").lineLimit(1).foregroundStyle(.secondary)
            } else if (2...3).contains(group.choices.count) && group.choices.allSatisfy({ title($0).count <= 14 }) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        ForEach(group.choices) { option in
                            Button {
                                group.pick(option.id, offline: offline, model: model, monitor: monitor)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "checkmark").font(.caption.bold())
                                        .opacity(selected == option.id ? 1 : 0).accessibilityHidden(true)
                                    Text(title(option)).lineLimit(1)
                                }.padding(.vertical, 3).padding(.horizontal, 4)
                            }
                            .buttonStyle(.bordered)
                            .tint(selected == option.id ? Color.accentColor : Color.secondary)
                            .disabled(!canSelect || !option.enabled)
                            .accessibilityValue(selected == option.id ? (offline ? "下次连接" : "已选") : "未选")
                            .help((offline ? "下次连接使用" : "切换到") + title(option))
                        }
                    }.fixedSize()
                    choicesMenu(offline: offline).disabled(!canSelect)
                }
            } else {
                choicesMenu(offline: offline).disabled(!canSelect)
            }
        }
    }

    private func choicesMenu(offline: Bool) -> some View {
        let strategyChoices = group.choices.filter(\.isVirtual)
        let concrete = group.concreteChoices
        return Menu {
            if !strategyChoices.isEmpty {
                Section("切换策略") {
                    ForEach(strategyChoices) { item in
                        Button {
                            group.pick(item.id, offline: offline, model: model, monitor: monitor)
                        } label: {
                            if item.id == selected { Label(title(item), systemImage: "checkmark") }
                            else { Text(title(item)) }
                        }.disabled(!item.enabled)
                    }
                }
            }
            Section(strategyChoices.isEmpty ? "可选出口" : "出口") {
                ForEach(concrete) { item in
                    Button {
                        group.pick(item.id, offline: offline, model: model, monitor: monitor)
                    } label: {
                        let delay = (model.isRunning && selected != nil && !item.tunnel) ? monitor.delayMS(for: item.id) : nil
                        let name = title(item) + (delay.map { "  ·  \($0) ms" } ?? "")
                        if item.id == selected { Label(name, systemImage: "checkmark") }
                        else { Text(name) }
                    }.disabled(!item.enabled)
                }
            }
        } label: {
            Text(choice.map(title) ?? (offline ? "预选出口…" : "暂不可用")).lineLimit(1)
        }.frame(minWidth: 140, idealWidth: 205, maxWidth: 270, alignment: .trailing)
        .accessibilityLabel((offline ? "预选" : "切换") + "「\(group.title)」")
        .accessibilityValue(choice.map(title) ?? (offline ? "预选出口…" : "暂不可用"))
    }
}

struct DraftConfigurationEditor: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("原始 JSON · 含凭据，请勿分享", systemImage: "doc.plaintext")
                    .font(.headline)
                Spacer()
                Button("重新载入") { model.loadDraft() }
                    .disabled(model.isBusy)
                Button("校验") { model.validate() }
                    .disabled(model.isBusy || model.draftSyntaxError != nil)
            }
            if let syntaxError = model.draftSyntaxError {
                Label("JSON 语法错误：\(syntaxError)", systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            TextEditor(text: Binding(
                get: { model.rawJSON },
                set: { model.updateRawDraft($0) }
            ))
            .font(.system(.callout, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(.separator, lineWidth: 0.5)
            )
            .disabled(!model.canEditDraft)
        }
    }
}

struct DraftCollectionDescriptor {
    let key: String
    let title: String
    let emptyMessage: String
    let addLabel: String
    let symbol: String
    var ordered: Bool { key != "subscriptions" && SteerUISpec.orderingPolicy(for: key) != nil }

    static let nodes = Self(key: "nodes", title: "节点库", emptyMessage: "尚未添加节点", addLabel: "添加节点", symbol: "point.3.connected.trianglepath.dotted")
    static let wireguard = Self(key:"wireguard_tunnels",title:"WireGuard 隧道",emptyMessage:"尚未添加隧道",addLabel:"添加隧道",symbol:"lock.shield")
    static let routes = Self(key: "routes", title: "路由", emptyMessage: "尚未添加路由", addLabel: "添加路由", symbol: "arrow.triangle.branch")
    static let dns = Self(key: "dns_profiles", title: "DNS 解析配置", emptyMessage: "尚未添加 DNS 解析配置", addLabel: "添加配置", symbol: "network")
    static let ruleSets = Self(key: "rule_sets", title: "远程规则集", emptyMessage: "尚未添加自定义远程规则集", addLabel: "添加规则集", symbol: "tray.and.arrow.down")
    static let rules = Self(key: "rules", title: "顺序规则", emptyMessage: "尚未添加规则", addLabel: "添加规则", symbol: "list.number")
    static let subscriptions = Self(key: "subscriptions", title: "来源", emptyMessage: "尚未添加来源，可使用订阅链接或本地文件", addLabel: "添加来源", symbol: "arrow.down.circle")
    static let proxies = Self(key: "local_proxies", title: "本地代理", emptyMessage: "尚未添加本地代理", addLabel: "添加入口", symbol: "rectangle.connected.to.line.below")
}

private struct NodeCollectionGroup: Identifiable {
    let id: String
    let label: String
    let count: Int
}

private struct SubscriptionStaleList: View {
    @ObservedObject var model: AppModel
    let status: SubscriptionRuntimeStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已失效节点", systemImage: "clock.badge.exclamationmark")
                    .font(.headline)
                Text(status.name?.isEmpty == false ? status.name! : "未命名来源")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(status.stale.count) 项")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ForEach(status.stale) { node in
                let routes = model.routesUsingSubscriptionNode(subscriptionID: status.id, nodeID: node.id)
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(node.name?.isEmpty == false ? node.name! : "未命名节点")
                                .fontWeight(.medium)
                            Label(SteerUISpec.subscriptionNodeMessage("stale_marker"), systemImage: "pin.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Text(routes.isEmpty
                             ? "未被任何路由使用，可以安全清理"
                             : SteerUISpec.subscriptionNodeErrorText(
                                 code: "NODE_STILL_REFERENCED", routes: routes, fallback: ""
                             ))
                            .font(.caption)
                            .foregroundStyle(routes.isEmpty ? Color.secondary : Color.red)
                    }
                    Spacer()
                    // Unsaved changes never block cleanup; routes that still use
                    // the node do, and cleaning reports them instead of the backend.
                    Button(SteerUISpec.subscriptionNodeActionLabel("clean")) {
                        model.cleanSubscriptionNode(subscriptionID: status.id, nodeID: node.id)
                    }
                    .disabled(model.isBusy || model.subscriptionOperationInProgress(status.id))
                    .help("只移除这个已失效节点；不会改变当前运行配置")
                }
                .padding(.vertical, 3)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }
}

private struct SubscriptionSourcePanel: View {
    @ObservedObject var model: AppModel
    let items: [DraftItem]

    @State private var showGuide = false

    private var guide: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("如何使用来源？").font(.headline)
            guideRow("增加节点", "添加订阅链接或本地文件，只勾选「自动应用节点」。Mihomo 仅导入 proxies，保留已有出口组。")
            guideRow("更换整套规则", "选择完整策略订阅，点「保存并同步」。同步成功后才会替换原来的托管规则、路由、DNS 和 WireGuard。")
            guideRow("订阅在内网", "编辑订阅的「下载出口」，选择对应的 WireGuard。先连接 Steer，再同步。其他流量仍按分流规则处理。")
            guideRow("临时换出口", "去「分流与出口」切换对应组，新连接立即使用所选出口。无需修改订阅。")
            guideRow("暂停更新", "取消节点勾选或暂停规则更新，已导入内容会保留。删除来源会清理它管理的内容。")
        }.padding(18).frame(width: 336, alignment: .leading)
    }

    private func guideRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        let selected = model.selectedRuleSource
        let imported = model.importedRuleSource
        let source = items.first { $0.identifier == selected }
        let owner = items.first { $0.identifier == imported }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("自动应用规则", selection: Binding(
                    get: { selected ?? "" },
                    set: { model.selectRuleSource($0.isEmpty ? nil : $0) }
                )) {
                    Text("暂停更新，保留已有规则").tag("")
                    Divider()
                    ForEach(items) { item in
                        Text(item.title + (item.enabled ? "" : "（已停用）"))
                            .tag(item.identifier).disabled(!item.enabled)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 340)
                .disabled(items.isEmpty || !model.canEditDraft || !model.activeSubscriptionOperationIDs.isEmpty)
                Spacer()
                Button("节点库") { model.navigateToDestination("nodes") }
                Button("分流与出口") { model.navigateToDestination("flow") }
                Button("怎么选？") { showGuide.toggle() }
                    .popover(isPresented: $showGuide, arrowEdge: .bottom) { guide }
            }.buttonStyle(.link)
            if let source, !source.enabled {
                Text("「\(source.title)」已停用，规则暂停更新。").foregroundStyle(.orange)
            } else if let selected, selected != imported {
                Text("同步成功后将替换\(owner.map { "「" + $0.title + "」的" } ?? "")托管规则、路由、DNS 和 WireGuard。其他来源的节点保留。")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if selected == nil, let owner {
                Text("规则已暂停更新，继续使用「\(owner.title)」上次导入的规则。").foregroundStyle(.secondary)
            } else {
                Text(owner.map { "已导入「" + $0.title + "」的规则。节点可多选，规则只选一个来源。" }
                    ?? "只增加节点时，保留当前规则来源。").foregroundStyle(.secondary)
            }
            if model.isDirty {
                Text(model.subscriptionSyncTarget == nil
                     ? "先保存修改，再同步需要更新的来源。取消勾选会保留已导入的内容。"
                     : "点「保存并同步」立即更新。仅保存会等到下次同步。")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }
}

private struct DefaultRuleCard: View {
    let item: DraftItem
    let detail: String
    let isBusy: Bool
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("默认规则", systemImage: "pin.fill")
                    .font(.headline)
                if item.title != "Default" {
                    Text(item.title).foregroundStyle(.secondary)
                }
                Spacer()
                Label("始终启用 · 固定在最后", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                Button(action: edit) {
                    Label("编辑规则", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .disabled(isBusy)
            }
            Text(detail)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.quaternary)
        )
    }
}

private struct CollectionListDropDelegate: DropDelegate {
    let targetID: String
    let entered: (String) -> Void
    let dropped: () -> Bool

    func validateDrop(info: DropInfo) -> Bool { true }
    func dropEntered(info: DropInfo) { entered(targetID) }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { dropped() }
}

func collectionDragPreviewOrder(_ ids: [String], moving sourceID: String, over targetID: String) -> [String] {
    guard sourceID != targetID,
          let sourceIndex = ids.firstIndex(of: sourceID),
          let targetIndex = ids.firstIndex(of: targetID) else { return ids }
    var order = ids
    let source = order.remove(at: sourceIndex)
    guard let adjustedTarget = order.firstIndex(of: targetID) else { return ids }
    order.insert(source, at: sourceIndex < targetIndex ? adjustedTarget + 1 : adjustedTarget)
    return order
}

struct DraftCollectionView: View {
    @ObservedObject var model: AppModel
    let descriptor: DraftCollectionDescriptor
    var regions = IPRegionDisplay()
    @State private var nodeRegions: [String: NodeRegionCache.Entry] = [:]
    @State private var selection: DraftItem.ID?
    @State private var editorTarget: DraftEditorTarget?
    @State private var pendingDeletion: DraftItem?
    @State private var actionError = ""
    @State private var blockedReferences: [UIObjectReference] = []
    @State private var nodeImportPresented = false
    @State private var wireGuardImportPresented = false
    @State private var nodeExportTarget: DraftItem?
    @State private var selectedNodeGroup = "_manual"
    @State private var didUserSelectNodeGroup = false
    @State private var nodeSortMode = "default"
    @State private var nodeSortWorstFirst = false
    @State private var draggedItemID: DraftItem.ID?
    @State private var dragPreviewIDs: [DraftItem.ID] = []

    private var allItems: [DraftItem] {
        descriptor.key == "nodes" ? model.nodeItems : model.draftItems(for: descriptor.key)
    }
    private func nodeGroups(from allItems: [DraftItem]) -> [NodeCollectionGroup] {
        guard descriptor.key == "nodes" else { return [] }
        var manualCount = 0
        var subscriptionCounts: [String: Int] = [:]
        for item in allItems {
            if let source = item.sourceSubscription {
                subscriptionCounts[source, default: 0] += 1
            } else {
                manualCount += 1
            }
        }
        var groups = [NodeCollectionGroup(id: "_manual", label: "手动节点", count: manualCount)]
        if subscriptionCounts.count > 1 {
            groups.append(NodeCollectionGroup(id: ":subscriptions", label: "全部来源", count: allItems.count - manualCount))
        }
        for subscription in model.draftItems(for: "subscriptions") {
            groups.append(NodeCollectionGroup(
                id: subscription.identifier,
                label: subscription.title,
                count: subscriptionCounts[subscription.identifier, default: 0]
            ))
        }
        return groups
    }
    private func activeNodeGroup(in groups: [NodeCollectionGroup]) -> String {
        if !didUserSelectNodeGroup,
           selectedNodeGroup == "_manual",
           groups.first(where: { $0.id == "_manual" })?.count == 0,
           let firstNonEmpty = groups.first(where: { $0.id != "_manual" && $0.count > 0 }) {
            return firstNonEmpty.id
        }
        return groups.contains(where: { $0.id == selectedNodeGroup }) ? selectedNodeGroup : "_manual"
    }
    private func configuredItems(from allItems: [DraftItem], activeGroup: String) -> [DraftItem] {
        if descriptor.key == "nodes" {
            let visible = allItems.filter {
                activeGroup == ":subscriptions" ? $0.subscriptionOwned : ($0.sourceSubscription ?? "_manual") == activeGroup
            }
            return model.nodeItemsSortedForDisplay(visible, mode: nodeSortMode, direction: nodeSortDirection)
        }
        if descriptor.key == "rules" {
            return allItems.filter { !isDefaultRule($0) }
        }
        return allItems
    }
    private func resolvedItems(from configured: [DraftItem]) -> [DraftItem] {
        guard !dragPreviewIDs.isEmpty else { return configured }
        let byID = Dictionary(uniqueKeysWithValues: configured.map { ($0.id, $0) })
        return dragPreviewIDs.compactMap { byID[$0] }
    }
    private var configuredItems: [DraftItem] {
        let currentAll = allItems
        let groups = nodeGroups(from: currentAll)
        return configuredItems(from: currentAll, activeGroup: activeNodeGroup(in: groups))
    }
    private var items: [DraftItem] { resolvedItems(from: configuredItems) }
    private var nodeSortDirection: String { nodeSortWorstFirst ? "worst_first" : "best_first" }
    private var orderingEnabled: Bool { descriptor.key != "nodes" || nodeSortMode == "default" }

    var body: some View {
        let currentAllItems = allItems
        let currentGroups = nodeGroups(from: currentAllItems)
        let currentActiveGroup = activeNodeGroup(in: currentGroups)
        let isSubNodeGroup = descriptor.key == "nodes" && currentActiveGroup != "_manual"
        let currentConfigured = configuredItems(from: currentAllItems, activeGroup: currentActiveGroup)
        let currentItems = resolvedItems(from: currentConfigured)
        let defaultRule = descriptor.key == "rules" ? currentAllItems.first(where: isDefaultRule) : nil
        let selectedItem = selection.flatMap { id in currentItems.first(where: { $0.id == id }) }
        let enabledVisibleIDs = descriptor.key == "nodes" ? currentItems.filter(\.enabled).map(\.identifier) : []
        let addresses: Set<String> = regions.enabled ? Set(currentItems.compactMap(\.serverIP)) : []

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(descriptor.title, systemImage: descriptor.symbol)
                    .font(.headline)
                Text(descriptor.key == "rule_sets" ? "1 项固定订阅 · \(currentAllItems.count) 项自定义" :
                     descriptor.key == "nodes" ? "\(currentItems.count) / \(currentAllItems.count) 项" : "\(currentAllItems.count) 项")
                    .foregroundStyle(.secondary)
                if descriptor.key == "nodes" {
                    Picker("节点分组", selection: Binding(
                        get: { currentActiveGroup },
                        set: {
                            didUserSelectNodeGroup = true
                            selectedNodeGroup = $0
                        }
                    )) {
                        ForEach(currentGroups) { group in
                            Text("\(group.label) · \(group.count)").tag(group.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220)
                    .onChange(of: selectedNodeGroup) { _ in selection = nil }
                }
                Spacer()
                if isSubNodeGroup {
                    subscriptionNodeHeaderActions(selectedItem: selectedItem)
                }
                if descriptor.key == "wireguard_tunnels" {
                    Button {
                        wireGuardImportPresented = true
                    } label: {
                        Label("导入 .conf", systemImage: "square.and.arrow.down")
                    }
                    .disabled(!model.canEditDraft || model.draftSyntaxError != nil)
                }
                if descriptor.key == "nodes" {
                    Button {
                        didUserSelectNodeGroup = true
                        selectedNodeGroup = "_manual"
                        nodeImportPresented = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                    .disabled(model.isBusy || model.draftSyntaxError != nil)
                    Menu("批量测速") {
                        Button("批量连接测试") {
                            model.runAllNodeProbes(download: false, nodeIDs: enabledVisibleIDs)
                        }
                        Button("批量下载测试") {
                            model.runAllNodeProbes(download: true, nodeIDs: enabledVisibleIDs)
                        }
                    }
                    .disabled(model.isBusy || model.isDirty || model.stoppingBatchNodeProbes || enabledVisibleIDs.isEmpty)
                }
                Button { addItem() } label: {
                    Label(descriptor.addLabel, systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy || model.draftSyntaxError != nil)
            }

            if descriptor.key == "rule_sets" {
                DatabaseSubscriptionView(kind: .geo)
            }
            if descriptor.key == "subscriptions", !currentItems.isEmpty {
                SubscriptionSourcePanel(model: model, items: currentItems)
            }

            Group {
                if descriptor.key == "nodes" {
                    nodeTable(items: currentItems, isSubscriptionNodeGroup: isSubNodeGroup)
                } else {
                    standardTable(items: currentItems)
                }
            }
            .disabled(!model.canEditDraft || model.draftSyntaxError != nil)
            .overlay {
                if let syntaxError = model.draftSyntaxError {
                    VStack(spacing: 9) {
                        Image(systemName: "xmark.octagon.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.red)
                        Text("JSON 配置格式有误")
                            .font(.headline)
                        Text(syntaxError)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                        Text("请先在“内核配置 → 配置详情 → 工作副本”中修复后再继续。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                } else if currentItems.isEmpty {
                    VStack(spacing: 9) {
                        Image(systemName: descriptor.symbol)
                            .font(.largeTitle)
                            .foregroundStyle(.tertiary)
                        if isSubNodeGroup {
                            Text(SteerUISpec.subscriptionNodeMessage("empty_group"))
                                .font(.headline)
                                .multilineTextAlignment(.center)
                        } else {
                            Text(descriptor.emptyMessage)
                                .font(.headline)
                            Text("使用右上角的“\(descriptor.addLabel)”创建工作副本条目。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: DraftItem.ID.self) { selected in
                if let id = selected.first, let item = currentItems.first(where: { $0.id == id }) {
                    if descriptor.ordered {
                        Button("上移") { move(item, offset: -1) }
                            .disabled(!canMove(item, offset: -1))
                        Button("下移") { move(item, offset: 1) }
                            .disabled(!canMove(item, offset: 1))
                        Divider()
                    }
                    if descriptor.key == "nodes" {
                        Button("导出链接") { nodeExportTarget = item }
                            .disabled(model.isBusy)
                        Divider()
                    }
                    if item.subscriptionOwned {
                        subscriptionNodeMenuItems(item)
                    } else {
                        Button(isManagedRouteSelector(item) ? "查看出口" : "编辑") { edit(item) }
                        if !isSystemRoute(item) && !isDefaultRule(item) && !isManagedRouteSelector(item) {
                            Button("删除", role: .destructive) {
                                requestDeletion(item)
                            }
                        }
                    }
                }
            } primaryAction: { selected in
                if let id = selected.first, let item = currentItems.first(where: { $0.id == id }) {
                    edit(item)
                }
            }

            if descriptor.key == "wireguard_tunnels", !model.runtime.wireguard.isEmpty {
                WireGuardPeerStatusCard(model: model)
            }

            if descriptor.key == "subscriptions", let selectedItem,
               let status = model.subscriptionStatus(selectedItem.identifier), !status.stale.isEmpty {
                SubscriptionStaleList(model: model, status: status)
            }

            if let defaultRule {
                DefaultRuleCard(
                    item: defaultRule,
                    detail: [model.policySourceLabel(defaultRule), runtimeDetail(defaultRule)]
                        .compactMap { $0 }.joined(separator: " · "),
                    isBusy: model.isBusy
                ) {
                    edit(defaultRule)
                }
            }

            if hasFooterMessage(isSubscriptionNodeGroup: isSubNodeGroup) {
                HStack {
                    if !actionError.isEmpty {
                        Label(actionError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } else if descriptor.key == "nodes", !model.subscriptionNodeError.isEmpty {
                        Label(model.subscriptionNodeError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } else if descriptor.key == "rules" {
                        Label("从上到下匹配，未命中时使用默认规则。编辑规则或调整顺序后，需保存并应用。", systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    } else if isSubNodeGroup {
                        Label(SteerUISpec.subscriptionNodeMessage("read_only_note"), systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .font(.caption)
            }
            if !blockedReferences.isEmpty {
                HStack(spacing: 8) {
                    Text("先修改引用：").foregroundStyle(.secondary)
                    ForEach(blockedReferences, id: \.sourceID) { reference in
                        let label = model.draftItems(for: reference.sourceCollection)
                            .first(where: { $0.identifier == reference.sourceID })?.title
                            ?? reference.sourceLabel
                        Button(label) {
                            model.focusValidationIssue(ValidationIssue(
                                code: "STILL_REFERENCED", objectType: reference.sourceObjectType,
                                objectID: reference.sourceID, option: reference.field,
                                message: "对象仍引用待删除项目"
                            ))
                        }
                        .buttonStyle(.link)
                    }
                }
                .font(.caption)
            }
        }
        .padding(24)
        .task(id: regions.revisionKey(addresses)) { await regions.load(addresses) }
        .sheet(item: $editorTarget) { target in
            DraftItemEditor(model: model, target: target)
        }
        .sheet(isPresented: $nodeImportPresented) {
            NodeImportSheet(model: model)
        }
        .sheet(isPresented: $wireGuardImportPresented) {
            WireGuardImportSheet(model: model)
        }
        .sheet(item: $nodeExportTarget) { item in
            NodeExportSheet(model: model, item: item)
        }
        .onAppear {
            openValidationFocus()
        }
        .onChange(of: model.validationFocus?.id) { _ in openValidationFocus() }
        .alert(
            "删除“\(pendingDeletion?.title ?? "项目")”？",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            )
        ) {
            Button("取消", role: .cancel) { pendingDeletion = nil }
            Button("删除", role: .destructive) {
                if let item = pendingDeletion {
                    model.removeDraftItem(from: descriptor.key, at: item.index)
                    selection = nil
                }
                pendingDeletion = nil
            }
        } message: {
            Text(descriptor.key == "subscriptions"
                 ? "此操作只修改工作副本；保存后，这个来源的节点也会一并删除。"
                 : "此操作只修改工作副本，应用前仍可重新载入系统配置。")
        }
    }

    private func nodeTable(items: [DraftItem], isSubscriptionNodeGroup: Bool) -> some View {
        let hosts = regions.enabled && regions.resolveNodeRegions ? Set(items.compactMap(\.nodeDomain)) : []
        let key = regions.revisionKey(hosts)
        return VStack(spacing: 0) {
            nodeListHeader(isSubscriptionNodeGroup: isSubscriptionNodeGroup)
            Divider()
            collectionList(items: items) { item in
                nodeListRow(item, isSubscriptionNodeGroup: isSubscriptionNodeGroup)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: key) { await loadNodeRegions(key) }
    }

    @MainActor
    private func loadNodeRegions(_ key: IPRegionDisplay.LookupKey) async {
        guard key.enabled, !key.addresses.isEmpty else {
            nodeRegions = [:]
            return
        }
        let cache = NodeRegionCache.shared
        let cached = await cache.cached(key.addresses)
        guard !Task.isCancelled else { return }
        nodeRegions = cached
        repeat {
            await withTaskGroup(of: (String, NodeRegionCache.Entry?).self) { group in
                let now = Date()
                var pending = key.addresses.filter {
                    guard let entry = nodeRegions[$0] else { return true }
                    return entry.revision != key.revision || !entry.fresh(at: now)
                }.makeIterator()
                func enqueue(_ host: String) {
                    group.addTask { (host, await cache.refresh(host, revision: key.revision)) }
                }
                for _ in 0..<4 {
                    if let host = pending.next() { enqueue(host) }
                }
                for await (host, entry) in group {
                    guard !Task.isCancelled else { return }
                    nodeRegions[host] = entry
                    if let host = pending.next() { enqueue(host) }
                }
            }
            await cache.save()
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
        } while !Task.isCancelled
    }

    private func standardTable(items: [DraftItem]) -> some View {
        VStack(spacing: 0) {
            standardListHeader
            Divider()
            collectionList(items: items) { item in standardListRow(item) }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func collectionList<Row: View>(
        items: [DraftItem],
        @ViewBuilder row: @escaping (DraftItem) -> Row
    ) -> some View {
        List(selection: $selection) {
            ForEach(items) { item in
                reorderableListRow(item) { row(item) }
                    .tag(item.id)
                    .contentShape(Rectangle())
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    private func hasFooterMessage(isSubscriptionNodeGroup: Bool) -> Bool {
        !actionError.isEmpty
            || (descriptor.key == "nodes" && !model.subscriptionNodeError.isEmpty)
            || descriptor.key == "rules"
            || isSubscriptionNodeGroup
    }

    private var nodeStatusWidth: CGFloat { 44 }
    private var nodeNameWidth: CGFloat { regions.enabled ? 152 : 128 }
    private var nodeKindWidth: CGFloat { 96 }
    private var nodeProbeWidth: CGFloat { 136 }
    private var nodeActionsWidth: CGFloat { 76 }
    private var nodeOrderWidth: CGFloat { 58 }

    private var standardStatusWidth: CGFloat { 44 }
    private var standardNameWidth: CGFloat { descriptor.key == "subscriptions" ? 144 : 172 }
    private var standardKindWidth: CGFloat { 96 }
    private var standardOrderWidth: CGFloat { 58 }
    private var standardActionsWidth: CGFloat {
        switch descriptor.key {
        case "routes": return 148
        case "subscriptions": return 112
        default: return 56
        }
    }

    private func nodeListHeader(isSubscriptionNodeGroup: Bool) -> some View {
        HStack(spacing: 8) {
            headerLabel("状态", width: nodeStatusWidth)
            headerLabel("名称", width: nodeNameWidth, alignment: .leading)
            headerLabel("类型", width: nodeKindWidth, alignment: .leading)
            nodeSortHeader("连接测速", mode: "connect", width: nodeProbeWidth)
            nodeSortHeader("下载测速", mode: "download", width: nodeProbeWidth)
            headerLabel("操作", width: nodeActionsWidth, alignment: .leading)
            headerLabel("详情", alignment: .leading)
            if !isSubscriptionNodeGroup {
                nodeOrderHeader(width: nodeOrderWidth)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }

    private var standardListHeader: some View {
        HStack(spacing: 10) {
            headerLabel(descriptor.key == "subscriptions" ? "启用" : "状态", width: standardStatusWidth)
            headerLabel("名称", width: standardNameWidth, alignment: .leading)
            if descriptor.key == "rules" {
                headerLabel("匹配条件与去向", alignment: .leading)
                headerLabel("编辑", width: standardActionsWidth, alignment: .leading)
            } else {
                headerLabel(descriptor.key == "subscriptions" ? "自动应用节点" : "类型", width: standardKindWidth, alignment: descriptor.key == "subscriptions" ? .center : .leading)
                headerLabel("操作", width: standardActionsWidth, alignment: .leading)
                headerLabel("详情", alignment: .leading)
            }
            if descriptor.ordered {
                headerLabel("顺序", width: standardOrderWidth)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }

    private func headerLabel(
        _ label: String,
        width: CGFloat? = nil,
        alignment: Alignment = .center
    ) -> some View {
        Text(label)
            .lineLimit(1)
            .frame(width: width, alignment: alignment)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: alignment)
    }

    private func nodeSortHeader(_ label: String, mode: String, width: CGFloat) -> some View {
        Button {
            cycleNodeSort(mode)
        } label: {
            HStack(spacing: 4) {
                Text(label)
                if nodeSortMode == mode {
                    Image(systemName: nodeSortWorstFirst ? "arrow.down" : "arrow.up")
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func nodeOrderHeader(width: CGFloat) -> some View {
        Button {
            nodeSortMode = "default"
            nodeSortWorstFirst = false
        } label: {
            HStack(spacing: 3) {
                Text("顺序")
                if nodeSortMode != "default" {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.caption2)
                }
            }
            .frame(width: width, alignment: .center)
        }
        .buttonStyle(.plain)
        .foregroundStyle(nodeSortMode != "default" ? Color.accentColor : Color.secondary)
        .help(nodeSortMode != "default" ? "点击恢复工作副本默认顺序" : "工作副本顺序")
    }

    private func nodeListRow(_ item: DraftItem, isSubscriptionNodeGroup: Bool) -> some View {
        HStack(spacing: 8) {
            statusCell(item).frame(width: nodeStatusWidth)
            nameCell(item).frame(width: nodeNameWidth, alignment: .leading)
            kindCell(item).frame(width: nodeKindWidth, alignment: .leading)
            nodeProbeCell(item, download: false).frame(width: nodeProbeWidth, alignment: .leading)
            nodeProbeCell(item, download: true).frame(width: nodeProbeWidth, alignment: .leading)
            collectionActions(item).frame(width: nodeActionsWidth, alignment: .leading)
            detailCell(item).frame(maxWidth: .infinity, alignment: .leading)
            if !isSubscriptionNodeGroup {
                orderingCell(item).frame(width: nodeOrderWidth)
            }
        }
        .padding(.vertical, 3)
    }

    private func standardListRow(_ item: DraftItem) -> some View {
        HStack(spacing: 10) {
            statusCell(item).frame(width: standardStatusWidth)
            VStack(alignment: .leading, spacing: 2) {
                nameCell(item)
                if let source = model.policySourceLabel(item) {
                    Text(source)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .help(source + "。再次同步时会更新这条配置。")
                } else if descriptor.key == "rules" || descriptor.key == "rule_sets" {
                    Text("本地").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: standardNameWidth, alignment: .leading)
            if descriptor.key == "rules" {
                detailCell(item).frame(maxWidth: .infinity, alignment: .leading)
                collectionActions(item).frame(width: standardActionsWidth, alignment: .leading)
            } else {
                if descriptor.key == "subscriptions" {
                    Toggle("自动应用节点", isOn: Binding(
                        get: { model.subscriptionScope(item).nodes },
                        set: { model.setSubscriptionNodes(item, enabled: $0) }
                    ))
                    .labelsHidden().toggleStyle(.checkbox)
                    .accessibilityLabel("自动应用 " + item.title + " 的节点")
                    .disabled(!item.enabled || !model.activeSubscriptionOperationIDs.isEmpty)
                    .frame(width: standardKindWidth)
                } else {
                    kindCell(item).frame(width: standardKindWidth, alignment: .leading)
                }
                collectionActions(item).frame(width: standardActionsWidth, alignment: .leading)
                detailCell(item).frame(maxWidth: .infinity, alignment: .leading)
            }
            if descriptor.ordered {
                orderingCell(item).frame(width: standardOrderWidth)
            }
        }
        .padding(.vertical, 3)
    }

    private var movableItems: [DraftItem] { items.filter(isMovable) }

    private func isMovable(_ item: DraftItem) -> Bool {
        guard !item.subscriptionOwned,
              let object = model.draftItemObject(for: descriptor.key, at: item.index) else { return false }
        return SteerUISpec.isMovable(collection: descriptor.key, object: object)
    }

    private func canMove(_ item: DraftItem, offset: Int) -> Bool {
        guard orderingEnabled, isMovable(item),
              let position = movableItems.firstIndex(where: { $0.id == item.id }) else { return false }
        return movableItems.indices.contains(position + offset)
    }

    private func move(_ item: DraftItem, offset: Int) {
        withAnimation(.snappy(duration: 0.16)) {
            if model.moveDraftItem(
                in: descriptor.key,
                identifiedBy: item.identifier,
                offset: offset,
                visibleIDs: movableItems.map(\.identifier)
            ) {
                selection = item.id
            }
        }
    }

    private func orderingRestriction(_ item: DraftItem) -> String {
        if item.subscriptionOwned { return "订阅节点按订阅中的顺序显示" }
        if descriptor.key == "nodes", !orderingEnabled { return "点击“顺序”列后可调整工作副本顺序" }
        if isDefaultRule(item) { return "Default 固定在最后" }
        if isSystemRoute(item) { return "系统路由顺序固定" }
        return "此项目不可移动"
    }

    private func rowDragEnabled(_ item: DraftItem) -> Bool {
        descriptor.ordered && orderingEnabled && isMovable(item)
    }

    private func cycleNodeSort(_ mode: String) {
        if nodeSortMode != mode {
            nodeSortMode = mode
            nodeSortWorstFirst = false
        } else if !nodeSortWorstFirst {
            nodeSortWorstFirst = true
        } else {
            nodeSortMode = "default"
            nodeSortWorstFirst = false
        }
    }

    @ViewBuilder
    private func reorderableListRow<Content: View>(
        _ item: DraftItem,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if rowDragEnabled(item) {
            content()
                .opacity(draggedItemID == item.id ? 0.25 : 1)
                .onDrop(
                    of: [UTType.utf8PlainText],
                    delegate: CollectionListDropDelegate(
                        targetID: item.id,
                        entered: previewListDrag(over:),
                        dropped: commitListDrag
                    )
                )
        } else {
            content()
        }
    }

    private func beginListDrag(_ item: DraftItem) -> NSItemProvider {
        let previewIDs = configuredItems.map(\.id)
        withTransaction(Transaction(animation: nil)) {
            draggedItemID = item.id
            dragPreviewIDs = previewIDs
        }
        return NSItemProvider(object: item.id as NSString)
    }

    private func listDragPreview(_ item: DraftItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.enabled ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(item.enabled ? Color.green : Color.secondary)
            Text(item.title).fontWeight(.semibold)
            Text(kindLabel(item)).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(runtimeDetail(item))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(width: 680)
        .modifier(GlassSurfaceModifier(cornerRadius: 10))
    }

    private func previewListDrag(over targetID: DraftItem.ID) {
        guard let sourceID = draggedItemID, sourceID != targetID else { return }
        withAnimation(.snappy(duration: 0.16)) {
            dragPreviewIDs = collectionDragPreviewOrder(dragPreviewIDs, moving: sourceID, over: targetID)
        }
    }

    private func commitListDrag() -> Bool {
        guard let sourceID = draggedItemID,
              let source = configuredItems.first(where: { $0.id == sourceID }),
              let index = dragPreviewIDs.firstIndex(of: sourceID) else {
            cancelListDrag()
            return false
        }
        let nextID = dragPreviewIDs.indices.contains(index + 1) ? dragPreviewIDs[index + 1] : nil
        let target = nextID.flatMap { id in configuredItems.first(where: { $0.id == id }) }
        withAnimation(.snappy(duration: 0.16)) {
            _ = model.moveDraftItem(
                in: descriptor.key,
                identifiedBy: source.identifier,
                before: target?.identifier
            )
            selection = source.id
            draggedItemID = nil
            dragPreviewIDs = []
        }
        return true
    }

    private func cancelListDrag() {
        withAnimation(.snappy(duration: 0.16)) {
            draggedItemID = nil
            dragPreviewIDs = []
        }
    }

    private func addItem() {
        if descriptor.key == "nodes" {
            didUserSelectNodeGroup = true
            selectedNodeGroup = "_manual"
        }
        guard let object = model.newDraftItemObject(for: descriptor.key) else { return }
        editorTarget = DraftEditorTarget(
            key: descriptor.key, index: nil, title: descriptor.addLabel,
            object: object
        )
    }

    private func enableActionLabel(_ item: DraftItem) -> String {
        SteerUISpec.subscriptionNodeActionLabel(item.enabled ? "disable" : "enable")
    }

    private func canToggleSubscriptionNode(_ item: DraftItem) -> Bool {
        !model.isBusy && model.pendingDraftAction == nil && !model.subscriptionNodeOperationInProgress(item)
    }

    private var canCopySubscriptionNode: Bool {
        model.canEditDraft && model.draftSyntaxError == nil
    }

    /// Unsaved changes never block cleanup; routes that still use the node
    /// do, and the model reports them when the button is used.
    private func canCleanSubscriptionNode(_ item: DraftItem) -> Bool {
        guard item.pinnedStale, let source = item.sourceSubscription else { return false }
        return !model.isBusy && !model.subscriptionNodeOperationInProgress(item)
            && !model.subscriptionOperationInProgress(source)
    }

    @ViewBuilder
    private func subscriptionNodeHeaderActions(selectedItem: DraftItem?) -> some View {
        let item = selectedItem?.subscriptionOwned == true ? selectedItem : nil
        Button {
            if let item { model.setSubscriptionNodeEnabled(item, enabled: !item.enabled) }
        } label: {
            if item?.enabled == false {
                Label(SteerUISpec.subscriptionNodeActionLabel("enable"), systemImage: "checkmark.circle")
            } else {
                Label(SteerUISpec.subscriptionNodeActionLabel("disable"), systemImage: "pause.circle")
            }
        }
        .disabled(item.map { !canToggleSubscriptionNode($0) } ?? true)
        Button {
            if let item { copyToManual(item) }
        } label: {
            Label(SteerUISpec.subscriptionNodeActionLabel("copy_to_manual"), systemImage: "doc.on.doc")
        }
        .disabled(item == nil || !canCopySubscriptionNode)
        if let item, item.pinnedStale {
            Button(role: .destructive) {
                cleanSubscriptionNode(item)
            } label: {
                Label(SteerUISpec.subscriptionNodeActionLabel("clean"), systemImage: "trash")
            }
            .disabled(!canCleanSubscriptionNode(item))
            .help("只移除这个已失效节点；不会改变当前运行配置")
        }
    }

    @ViewBuilder
    private func subscriptionNodeMenuItems(_ item: DraftItem) -> some View {
        Button(enableActionLabel(item)) {
            model.setSubscriptionNodeEnabled(item, enabled: !item.enabled)
        }
        .disabled(!canToggleSubscriptionNode(item))
        Button(SteerUISpec.subscriptionNodeActionLabel("copy_to_manual")) { copyToManual(item) }
            .disabled(!canCopySubscriptionNode)
        if item.pinnedStale {
            Button(SteerUISpec.subscriptionNodeActionLabel("clean"), role: .destructive) {
                cleanSubscriptionNode(item)
            }
            .disabled(!canCleanSubscriptionNode(item))
        }
    }

    private func copyToManual(_ item: DraftItem) {
        guard let copied = model.copySubscriptionNodeToManual(item) else {
            actionError = "无法\(SteerUISpec.subscriptionNodeActionLabel("copy_to_manual"))"
            return
        }
        actionError = ""
        blockedReferences = []
        didUserSelectNodeGroup = true
        selectedNodeGroup = "_manual"
        selection = copied.id
        edit(copied)
    }

    private func cleanSubscriptionNode(_ item: DraftItem) {
        guard let source = item.sourceSubscription else { return }
        actionError = ""
        // Draft routes that block the cleanup become jump links; the model
        // lists every blocking route, Saved ones included, in its message.
        blockedReferences = model.nodeReferences(item.identifier)
        model.cleanSubscriptionNode(subscriptionID: source, nodeID: item.identifier)
    }

    private func edit(_ item: DraftItem) {
        guard !item.subscriptionOwned,
              let object = model.draftItemObject(for: descriptor.key, at: item.index) else { return }
        editorTarget = DraftEditorTarget(
            key: descriptor.key, index: item.index, title: item.title,
            object: object
        )
    }

    private func requestDeletion(_ item: DraftItem) {
        if let reason = model.deletionBlockReason(for: descriptor.key, at: item.index) {
            actionError = reason
            blockedReferences = model.deletionReferences(for: descriptor.key, at: item.index)
            return
        }
        actionError = ""
        blockedReferences = []
        pendingDeletion = item
    }

    private func openValidationFocus() {
        let objectType = [
            "wireguard_tunnels":"wireguard_tunnel", "nodes": "node", "routes": "route", "dns_profiles": "dns_profile",
            "local_proxies": "local_proxy", "rule_sets": "rule_set", "rules": "rule", "subscriptions": "subscription",
        ][descriptor.key]
        guard let objectType,
              let issue = model.takeValidationFocus(objectType: objectType),
              let objectID = issue.objectID,
              let item = allItems.first(where: { $0.identifier == objectID }) else { return }
        if descriptor.key == "nodes" {
            didUserSelectNodeGroup = true
            selectedNodeGroup = item.sourceSubscription ?? "_manual"
        }
        selection = item.id
        guard !item.subscriptionOwned,
              let object = model.draftItemObject(for: descriptor.key, at: item.index) else {
            if let option = issue.option, !option.isEmpty {
                actionError = "已定位只读对象「\(item.title)」· \(localizedFieldOptionLabel(option))"
            } else {
                actionError = "已定位只读对象「\(item.title)」"
            }
            return
        }
        editorTarget = DraftEditorTarget(
            key: descriptor.key, index: item.index, title: item.title,
            object: object, focusOption: issue.option
        )
    }

    private func isRequiredDirect(_ item: DraftItem) -> Bool {
        descriptor.key == "routes" && item.kind.caseInsensitiveCompare("direct") == .orderedSame
    }

    private func isRouteSelector(_ item: DraftItem) -> Bool {
        descriptor.key == "routes" && item.kind == "selector"
    }

    private func isManagedRouteSelector(_ item: DraftItem) -> Bool {
        isRouteSelector(item) && item.sourceSubscription?.isEmpty == false
    }

    private func kindLabel(_ item: DraftItem) -> String {
        if isRouteSelector(item) { return "出口组" }
        if descriptor.key == "routes", item.kind.caseInsensitiveCompare("block") == .orderedSame {
            return "REJECT"
        }
        if descriptor.key == "rule_sets" {
            if item.kind.caseInsensitiveCompare("binary") == .orderedSame { return "SRS" }
            if item.kind.caseInsensitiveCompare("source") == .orderedSame { return "JSON" }
        }
        return item.kind.isEmpty ? "—" : item.kind.uppercased()
    }

    private func isSystemRoute(_ item: DraftItem) -> Bool {
        descriptor.key == "routes" && ["direct", "block"].contains(item.kind.lowercased())
    }

    private func isDefaultRule(_ item: DraftItem) -> Bool {
        descriptor.key == "rules" && item.kind.caseInsensitiveCompare("default") == .orderedSame
    }

    @ViewBuilder
    private func statusCell(_ item: DraftItem) -> some View {
        let memberLocked = descriptor.key == "routes" && item.enabled && model.isSelectorMember(item.identifier)
        if item.subscriptionOwned || isRequiredDirect(item) || isManagedRouteSelector(item) || memberLocked {
            Label(item.enabled ? "启用" : "停用", systemImage: "lock.fill")
                .labelStyle(.iconOnly)
                .foregroundStyle(item.enabled ? Color.green : Color.secondary)
                .help(item.subscriptionOwned
                      ? SteerUISpec.subscriptionNodeMessage("read_only_note")
                      : isRequiredDirect(item) ? "系统直连路由始终启用" : "出口组及其成员受保护，请在「分流与出口」中切换出口")
        } else {
            let enabled = Binding(
                get: {
                    model.draftItemEnabled(in: descriptor.key, identifiedBy: item.identifier) ?? item.enabled
                },
                set: { newValue in
                    let current = model.draftItemEnabled(in: descriptor.key, identifiedBy: item.identifier) ?? item.enabled
                    guard newValue != current else { return }
                    model.setDraftItemEnabled(in: descriptor.key, identifiedBy: item.identifier, enabled: newValue)
                }
            )
            Toggle("", isOn: enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(descriptor.key == "subscriptions" && !model.activeSubscriptionOperationIDs.isEmpty)
                .id("\(item.id):enabled")
        }
    }

    private func nodeRegion(_ item: DraftItem) -> IPRegion? {
        guard regions.enabled, descriptor.key == "nodes" else { return nil }
        if let ip = item.serverIP { return regions[ip] }
        return regions.resolveNodeRegions ? item.nodeDomain.flatMap { nodeRegions[$0]?.region } : nil
    }

    private func nodeFlagHelp(_ item: DraftItem, _ region: IPRegion) -> String {
        if regions.enabled, regions.resolveNodeRegions, let host = item.nodeDomain, let entry = nodeRegions[host] {
            return "\(host) → \(entry.ip)\n\(region.summary)\n上次解析：\(entry.resolved.formatted())"
        }
        return (item.serverIP ?? "") + "\n" + region.summary
    }

    private func nameCell(_ item: DraftItem) -> some View {
        let info = nodeRegion(item)
        return HStack(spacing: 6) {
            if let info {
                Text(info.location.flag)
                    .fixedSize()
                    .help(nodeFlagHelp(item, info))
                    .accessibilityLabel(info.summary)
            }
            Text(info?.nodeTitle(item.title) ?? item.title)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(item.title)
            if descriptor.key == "nodes", item.pinnedStale {
                Label(SteerUISpec.subscriptionNodeMessage("stale_marker"), systemImage: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize()
                    .help("原订阅中已不再包含此节点；因仍在使用而暂时保留")
            }
            Spacer(minLength: 0)
        }
    }

    private func kindCell(_ item: DraftItem) -> some View {
        Text(kindLabel(item))
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func detailCell(_ item: DraftItem) -> some View {
        let detail = runtimeDetail(item)
        return VStack(alignment: .leading, spacing: 2) {
            if descriptor.key == "nodes", let source = item.sourceSubscription,
               let sub = model.draftItems(for: "subscriptions").first(where: { $0.identifier == source }) {
                Text(sub.title).font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }
            if descriptor.key == "subscriptions" {
                let status = model.subscriptionStatus(item.identifier)
                let scope = model.subscriptionScope(item)
                let paused = !item.enabled || (!scope.nodes && !scope.rules)
                Text(detail).font(.callout).lineLimit(2).help(detail)
                let path = model.isFileSource(item) ? "本地文件 · " + item.detail
                    : "订阅链接 · " + item.detail + " · 下载出口：" + model.subscriptionDownloadLabel(item)
                Text(path).font(.caption).lineLimit(1).help(path)
                if model.subscriptionOperationInProgress(item.identifier) {
                    Text("正在同步…").foregroundStyle(.secondary).font(.caption)
                } else if paused {
                    Text("暂停更新，保留已导入内容").foregroundStyle(.secondary).font(.caption)
                } else if let block = model.downloadBlock(item) {
                    Text(block).foregroundStyle(.secondary).font(.caption)
                } else if let hint = status?.failureHint {
                    Label(hint, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.caption).lineLimit(2).help(hint)
                    if let last = status?.lastSuccessLabel {
                        Text("沿用 " + last + " 的内容").foregroundStyle(.secondary).font(.caption)
                    }
                } else if let last = status?.lastSuccessLabel {
                    Text("上次同步 " + last + (status?.skipped ?? 0 > 0 ? " · 跳过 \(status?.skipped ?? 0) 项" : ""))
                        .foregroundStyle(.secondary).font(.caption)
                } else {
                    Text("尚未同步").foregroundStyle(.secondary).font(.caption)
                }
            } else {
                HStack(spacing: 5) {
                    if descriptor.key == "nodes" {
                        if let info = nodeRegion(item), info.isBroadcast {
                            Text("广播 IP").font(.caption2.weight(.medium))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                                .fixedSize().help(nodeFlagHelp(item, info))
                        }
                    } else if let ip = item.serverIP { regions.badge(ip) }
                    Text(detail).font(.callout.monospaced())
                        .lineLimit(descriptor.key == "rules" ? 3 : 1)
                        .foregroundStyle(.secondary).help(detail)
                }
            }
            if descriptor.key != "nodes" {
                let probes = probePresentations(item)
                if !probes.isEmpty {
                    HStack(spacing: 10) {
                        ForEach(probes) { result in
                            Text("\(result.id == "download" ? "下载" : "连接") \(result.compact)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(result.stale ? Color.orange : (result.ok ? Color.green : Color.red))
                                .help(result.text)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func orderingCell(_ item: DraftItem) -> some View {
        if descriptor.ordered {
            let movable = orderingEnabled && isMovable(item)
            let help = movable ? "拖动或使用上移/下移调整工作副本顺序" : orderingRestriction(item)
            let handle = HStack(spacing: 7) {
                if orderingEnabled {
                    Text(item.index + 1, format: .number)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Image(systemName: movable ? "line.3.horizontal" : "pin.fill")
                    .foregroundStyle(orderingEnabled ? .secondary : .tertiary)
            }
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
                .background(
                    Color.secondary.opacity(movable ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .help(help)
                .accessibilityLabel(movable ? "拖动 \(item.title) 调整顺序" : "\(item.title) \(help)")
            if rowDragEnabled(item) {
                handle.onDrag { beginListDrag(item) } preview: { listDragPreview(item) }
            } else {
                handle
            }
        }
    }

    private func collectionActions(_ item: DraftItem) -> some View {
        HStack(spacing: 8) {
            if descriptor.key == "nodes" {
                Button { nodeExportTarget = item } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(model.isBusy)
                .help("导出节点分享链接")
            }
            if descriptor.key == "routes", item.kind == "single" {
                probeButton(item: item, scope: "routes", download: false)
                probeButton(item: item, scope: "routes", download: true)
            } else if descriptor.key == "subscriptions" {
                Button { model.updateSubscription(item.identifier) } label: {
                    if model.subscriptionOperationInProgress(item.identifier) {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(model.subscriptionStatus(item.identifier)?.lastFailureIsLatest == true ? "重试" : "同步")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(model.subscriptionUpdateBlock(item) != nil)
                .help(model.subscriptionUpdateBlock(item) ?? "立即同步所选内容，连接中会自动应用")
                .accessibilityLabel("立即同步 " + item.title)
            }
            if item.subscriptionOwned {
                Menu {
                    subscriptionNodeMenuItems(item)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.isBusy || model.subscriptionNodeOperationInProgress(item))
                .help(SteerUISpec.subscriptionNodeMessage("read_only_note"))
                if model.subscriptionNodeOperationInProgress(item) {
                    ProgressView().controlSize(.small)
                }
            } else {
                Button { edit(item) } label: {
                    Image(systemName: isManagedRouteSelector(item) ? "info.circle" : "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .help(isManagedRouteSelector(item) ? "查看订阅中的出口" : "编辑工作副本")
                if !isSystemRoute(item) && !isDefaultRule(item) && !isManagedRouteSelector(item) {
                    Button(role: .destructive) {
                        requestDeletion(item)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func nodeProbeCell(_ item: DraftItem, download: Bool) -> some View {
        let presentation = model.latestProbePresentation(
            scope: "nodes", objectID: item.identifier, download: download
        )
        return HStack(spacing: 6) {
            probeButton(item: item, scope: "nodes", download: download)
            if let presentation {
                Text(presentation.compact)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(
                        presentation.stale ? Color.orange : (presentation.ok ? Color.green : Color.red)
                    )
                    .help(presentation.text)
            }
        }
    }

    private func probePresentations(_ item: DraftItem) -> [ProbeLatestPresentation] {
        guard descriptor.key == "nodes" || descriptor.key == "routes" else { return [] }
        return [false, true].compactMap { download in
            model.latestProbePresentation(scope: descriptor.key, objectID: item.identifier, download: download)
        }
    }

    @ViewBuilder
    private func probeButton(item: DraftItem, scope: String, download: Bool) -> some View {
        let running = model.probeInProgress(scope: scope, objectID: item.identifier, download: download)
        Button {
            model.runProbe(
                kind: "speedtest",
                nodeID: scope == "nodes" ? item.identifier : nil,
                routeID: scope == "routes" ? item.identifier : nil,
                download: download
            )
        } label: {
            if running {
                ProgressView().controlSize(.small)
            } else {
                Label(download ? "下载" : "连接", systemImage: download ? "arrow.down.circle" : "network")
                    .font(.caption)
            }
        }
        .buttonStyle(.borderless)
        .help(!item.enabled ? "已停用对象不能测试" : (download ? "下载测速" : (scope == "routes" ? "路由链连接测试" : "连接测试")))
        .disabled(model.isDirty || running || !item.enabled)
    }

    private func runtimeDetail(_ item: DraftItem) -> String {
        guard descriptor.key == "subscriptions", let status = model.subscriptionStatus(item.identifier) else {
            return item.detail.isEmpty ? "—" : item.detail
        }
        var parts = ["\(status.current) 个节点"]
        if status.ruleCount > 0 { parts.append("\(status.ruleCount) 条规则") }
        if let interval = status.updateInterval, !interval.isEmpty {
            parts.append(interval.last == "h" && Int(interval.dropLast()) != nil ? "每 " + interval.dropLast() + " 小时" : "每 " + interval)
        } else { parts.append("仅手动") }
        if !status.stale.isEmpty { parts.append("\(status.stale.count) 失效") }
        return parts.joined(separator: " · ")
    }
}

struct DiagnosticsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("连通性探测") {
                HStack {
                    overviewProbeButton("测试直连 URL", kind: "direct")
                    overviewProbeButton("测试代理 URL", kind: "proxy")
                    overviewProbeButton("测试下载 URL", kind: "speedtest", download: true)
                }
                overviewProbeResult("直连 URL", kind: "direct")
                overviewProbeResult("代理 URL", kind: "proxy")
                overviewProbeResult("下载 URL", kind: "speedtest")
            }
            if !model.diagnosticsWarnings.isEmpty {
                Section("诊断数据") {
                    ForEach(Array(model.diagnosticsWarnings.prefix(3)), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    }
                }
            }
            Section("配置校验") {
                if let validation = model.validation {
                    LabeledContent("结果", value: validation.ok ? "通过" : "失败")
                    ForEach(validation.errors) { issue in
                        issueRow(issue, isError: true)
                    }
                    ForEach(validation.warnings) { issue in
                        issueRow(issue, isError: false)
                    }
                } else {
                    Label("尚未校验", systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
                Button("校验当前工作副本") { model.validate() }
                    .disabled(model.isBusy)
            }
            Section("系统 DNS 接管检查") {
                if let capture = model.diagnosticsDNSCapture {
                    LabeledContent("结果", value: capture.configured ? "已配置" : "未确认")
                    LabeledContent(
                        "详情",
                        value: capture.detail == "the published Active generation contains the expected port-53 capture artifacts"
                            ? "系统 DNS 接管已配置"
                            : capture.detail
                    )
                } else {
                    Label("尚未检查系统 DNS 接管状态", systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            Section("服务状态") {
                LabeledContent("运行状态", value: model.runtimeHasProblem ? "异常" : (model.isRunning ? "正常" : "未连接"))
                if !model.runtime.error.isEmpty {
                    LabeledContent("错误", value: model.runtime.error)
                }
                Button("刷新状态") { model.refreshStatus() }
                    .disabled(model.isBusy)
            }
            Section("最近应用") {
                if let apply = model.runtime.lastApply {
                    LabeledContent("结果", value: apply.result.ok ? "成功" : "失败")
                    if SteerUISpec.showsUnchangedRuntimeNotice(apply.result) {
                        Label(SteerUISpec.unchangedRuntimeNotice, systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    if let error = apply.result.error, !error.isEmpty {
                        LabeledContent("错误", value: error)
                    }
                } else {
                    Text("尚无应用记录").foregroundStyle(.secondary)
                }
            }
            Section("最近消息") {
                Text(model.message.isEmpty ? "—" : model.message)
                    .textSelection(.enabled)
            }
            Section("最近日志") {
                if model.diagnosticsLog.isEmpty {
                    Label("尚未读取日志", systemImage: "doc.text.magnifyingglass")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(model.diagnosticsLog)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(minHeight: 220, maxHeight: 320)
                }
                HStack(spacing: 10) {
                    Button("刷新日志") { model.refreshLogs() }
                        .disabled(model.isBusy)
                    Button("清空日志", role: .destructive) { model.clearLogs() }
                        .disabled(model.isBusy)
                }
            }
            Section {
                Button("刷新全部诊断") { model.refreshDiagnostics() }
                    .disabled(model.isBusy)
            }
        }
        .formStyle(.grouped)
        .task {
            if model.diagnosticsLog.isEmpty { model.refreshLogs() }
        }
    }

    @ViewBuilder
    private func overviewProbeButton(_ title: String, kind: String, download: Bool = false) -> some View {
        let running = model.overviewProbeInProgress(kind)
        Button {
            model.runProbe(kind: kind, download: download)
        } label: {
            if running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(title)
                }
            } else {
                Text(title)
            }
        }
        .disabled(running)
        .help("使用设备当前网络环境进行测试")
    }

    @ViewBuilder
    private func overviewProbeResult(_ title: String, kind: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LabeledContent(title, value: model.overviewProbeSummary(kind))
            if let detail = model.overviewProbeDetail(kind) {
                Text(detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(model.overviewProbeIsStale(kind) ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func issueRow(_ issue: ValidationIssue, isError: Bool) -> some View {
        return Button {
            model.focusValidationIssue(issue)
        } label: {
            HStack {
                Label(Self.validationIssueMessage(issue), systemImage: isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(isError ? .red : .orange)
                Spacer()
                if issue.destinationPage != nil {
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(issue.destinationPage == nil)
    }

    static func validationIssueMessage(_ issue: ValidationIssue) -> String {
        switch issue.code {
        case "REQUIRED": return "必填字段尚未填写"
        case "DANGLING_NODE": return "所选节点不存在"
        case "DANGLING_DETOUR": return "所选前置路由不存在"
        case "DANGLING_DNS_PROFILE": return "所选 DNS Profile 不存在"
        case "DANGLING_ROUTE": return "所选路由不存在"
        case "DANGLING_LOCAL_PROXY": return "所选本地代理入口不存在"
        case "DISABLED_NODE": return "所选节点已停用"
        case "DISABLED_DETOUR": return "所选前置路由已停用"
        case "DISABLED_DNS_PROFILE": return "所选 DNS Profile 已停用"
        case "DISABLED_ROUTE": return "所选路由已停用"
        case "DISABLED_LOCAL_PROXY": return "所选本地代理入口已停用"
        case "ROUTE_DETOUR_CYCLE": return "前置代理链存在循环引用"
        case "LOCAL_PROXY_AUTH_REQUIRED": return "该监听地址允许其他设备连接，必须设置用户名和密码"
        case "INVALID_DURATION": return "\(SteerUISpec.nodeFieldLabel("hop_interval"))必须是大于零的时长"
        case "INVALID_UPDATE_INTERVAL": return "更新间隔必须是大于零的时长"
        case "INSECURE_TLS": return "TLS 证书验证已关闭"
        case "SUBSCRIPTION_NODE_STALE": return "订阅已不再提供此节点，请尽快修改引用该节点的路由"
        case "PORT_COLLISION": return "监听地址与另一个已启用的本地入口冲突"
        case "INVALID_LISTEN_ADDRESS": return "监听地址必须是 IPv4 或 IPv6 地址，不能填写域名"
        case "INCOMPLETE_LOCAL_PROXY_AUTH": return "用户名和密码必须同时设置或同时留空"
        case "DEFAULT_COUNT": return "必须有且仅有一条已启用的 Default 规则"
        case "DIRECT_ROUTE_COUNT": return "必须有且仅有一条已启用的直连（Direct）路由"
        case "RULE_AFTER_DEFAULT": return "已启用的规则不能位于 Default 规则之后"
        case "DEFAULT_HAS_MATCH": return "Default 规则不能设置匹配条件"
        case "EMPTY_MATCH": return "普通规则必须至少设置一个匹配条件"
        case "BOOTSTRAP_NOT_IP": return "Bootstrap DNS 服务器必须填写 IP 地址"
        case "INVALID_DOMAIN_STRATEGY": return "域名解析策略无效"
        case "INVALID_INTERFACE": return "默认出站接口名称无效"
        case "INVALID_INFRA_DOMAIN": return "基础服务直连域名格式无效"
        case "INVALID_CACHE_CAPACITY": return "DNS 缓存容量必须在 1,024 到 10,000,000 之间"
        case "INVALID_PORT": return "端口号必须在 1 到 65535 之间"
        case "INVALID_PROBE_URL": return "探测地址必须是有效的 HTTPS URL，且不能包含凭据或 # 片段"
        case "INVALID_SUBSCRIPTION_URL": return "请填写 HTTP 或 HTTPS 订阅链接，或选择本地文件"
        case "INVALID_LOCAL_SOURCE": return "本地文件仅支持手动同步，无需下载出口"
        case "MULTIPLE_RULE_SOURCES": return "请在「来源」页选择唯一的分流规则来源"
        case "INVALID_SUBSCRIPTION_MODE": return "订阅模式无效（仅支持仅节点或完整分流策略）"
        case "INVALID_RULESET_FORMAT": return "远程规则集格式无效（仅支持 binary 或 source）"
        case "INVALID_RULESET_URL": return "远程规则集地址必须是有效的 HTTP 或 HTTPS URL"
        case "INVALID_RULESET_DETOUR": return "远程规则集的下载路由不能选择拒绝（Reject）出口"
        case "DANGLING_RULESET": return "所选远程规则集不存在"
        case "DISABLED_RULESET": return "所选远程规则集已停用"
        case "DUPLICATE_RULESET": return "同一条规则中重复选择了相同的远程规则集"
        case "INVALID_DOMAIN_MATCH": return "域名匹配表达式格式无效"
        case "INVALID_IP_CIDR": return "IP 或 CIDR 格式无效"
        case "INVALID_GEO_CATEGORY": return "Geo 规则分类不存在或格式无效"
        case "PLATFORM_UNSUPPORTED_SOURCE_MAC": return "当前平台不支持源 MAC 地址匹配"
        case "PLATFORM_UNSUPPORTED_WIREGUARD": return "当前平台不支持托管 WireGuard 隧道"
        case "GLOBAL_DUPLICATE_ID", "INVALID_ID": return "配置标识冲突或格式无效"
        case "AMBIGUOUS_ROUTE_NODES", "DUPLICATE_ROUTE_NODE": return "路由中的节点配置冲突或重复"
        case "AMBIGUOUS_ROUTE_UDP_NODES", "DUPLICATE_ROUTE_UDP_NODE": return "路由中的 UDP 节点配置冲突或重复"
        case "ROUTE_UDP_NODE_NOT_IN_PRIMARY": return "UDP 节点必须属于主候选节点池"
        case "INCOMPLETE_REALITY": return "REALITY 配置缺少必填参数"
        default:
            if let shared = SteerUISpec.subscriptionNodeValidationIssueText(code: issue.code) {
                return shared
            }
            if issue.code == "REQUIRED" || issue.code.hasPrefix("REQUIRED_") || issue.code.hasPrefix("INCOMPLETE_") {
                return "必填配置缺失或不完整"
            }
            if issue.code.hasPrefix("INVALID_") {
                return "字段格式或取值无效"
            }
            if issue.code.hasPrefix("UNSUPPORTED_") {
                return "当前配置使用了不支持的选项"
            }
            if issue.code.hasPrefix("UNEXPECTED_") {
                return "当前类型不支持该字段"
            }
            return "配置项校验未通过"
        }
    }

}

struct SystemView: View {
    @ObservedObject var model: AppModel
    @State private var showingUninstall = false
    @State private var showingDeleteUserData = false
    @State private var showComponentDetails = false
    @State private var showStoragePaths = false

    private var statusTitle: String {
        if model.systemComponentsUpdateAvailable { return "有可用更新" }
        if let problem = model.componentProblem { return problem.detail }
        if model.systemComponentsNeedRepair { return "安装不完整" }
        return model.systemComponentsInstalled ? "已安装并就绪" : "未安装"
    }

    private var statusSymbol: String {
        if model.componentProblem != nil { return "exclamationmark.triangle.fill" }
        if model.systemComponentsUpdateAvailable { return "arrow.down.circle.fill" }
        if model.systemComponentsNeedRepair { return "wrench.and.screwdriver.fill" }
        return model.systemComponentsInstalled ? "checkmark.seal.fill" : "shippingbox"
    }

    private var statusColor: Color {
        model.componentProblem == nil && model.systemComponentsInstalled && !model.systemComponentsUpdateAvailable ? .green : .orange
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("后台组件状态") {
                    HStack(spacing: 10) {
                        Label(statusTitle, systemImage: statusSymbol)
                            .foregroundStyle(statusColor)
                        if model.systemComponentsUpdateAvailable, model.embeddedInstallerAvailable {
                            Button("更新系统组件…") { model.installSystemComponents() }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.isBusy)
                        } else if model.systemComponentsNeedRepair, model.embeddedInstallerAvailable {
                            Button("修复组件…") { model.installSystemComponents() }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.isBusy)
                        } else if !model.systemComponentsInstalled, model.embeddedInstallerAvailable {
                            Button("安装系统组件…") { model.installSystemComponents() }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.isBusy)
                        }
                    }
                }
                if model.systemComponentsInstalled, model.embeddedInstallerAvailable,
                   let vpn = model.systemComponentFacts.first(where: { $0.id == "vpn_profile" }),
                   vpn.state == .inactive, !model.systemComponentsUpdateAvailable, !model.systemComponentsNeedRepair {
                    LabeledContent("VPN 配置") {
                        Text("仅添加配置，保持断开").foregroundStyle(.secondary)
                        Button("准备 VPN 配置…") { model.installSystemComponents() }
                            .disabled(model.isBusy)
                    }
                }
                if model.systemComponentsHaveArtifacts, model.embeddedUninstallerAvailable {
                    LabeledContent("卸载后台服务") {
                        Button("卸载系统组件…", role: .destructive) { showingUninstall = true }
                            .disabled(model.isBusy)
                    }
                }
            } header: {
                Text("系统组件")
            } footer: {
                Text("更新或修复后台组件会保留现有配置。")
            }

            Section("应用版本") {
                LabeledContent("Steer 版本", value: model.versions.helper)
            }

            Section("高级详情") {
                if !model.systemComponentFacts.isEmpty {
                    DisclosureGroup("组件健康检查（\(model.systemComponentFacts.count) 项）", isExpanded: $showComponentDetails) {
                        ForEach(model.systemComponentFacts) { fact in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Label(fact.label, systemImage: componentSymbol(fact.state))
                                        .foregroundStyle(componentColor(fact.state))
                                    Spacer()
                                    Text(fact.detail)
                                        .font(.caption)
                                        .foregroundStyle(fact.ready ? .secondary : componentColor(fact.state))
                                }
                                Text(fact.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                DisclosureGroup("本地存储路径（Network Extension / App Group）", isExpanded: $showStoragePaths) {
                    let paths = NEStoragePaths.shared
                    pathRow("App Group", SteerConstants.appGroupIdentifier)
                    pathRow("配置", paths.configPath)
                    pathRow("运行目录", paths.runDirectory)
                    pathRow("状态目录", paths.stateDirectory)
                    pathRow("隧道日志", paths.logPath)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("卸载 Steer 系统组件？", isPresented: $showingUninstall, titleVisibility: .visible) {
            Button("卸载并保留用户数据", role: .destructive) {
                model.uninstallSystemComponents(removeUserData: false)
            }
            Button("同时删除用户数据…", role: .destructive) {
                DispatchQueue.main.async { showingDeleteUserData = true }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止 Steer 服务并删除系统组件；用户配置、运行状态和日志默认保留。")
        }
        .alert("同时删除用户数据？", isPresented: $showingDeleteUserData) {
            Button("永久删除配置、状态与日志", role: .destructive) {
                model.uninstallSystemComponents(removeUserData: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会额外删除本机保存的配置、状态与日志，无法从 Steer 恢复。")
        }
    }

    private func pathRow(_ title: String, _ path: String) -> some View {
        LabeledContent(title) {
            Text(path)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
    }

    private func componentSymbol(_ state: SystemComponentFact.State) -> String {
        switch state {
        case .ready: return "checkmark.circle.fill"
        case .inactive: return "pause.circle"
        case .outdated: return "arrow.down.circle.fill"
        case .missing: return "questionmark.circle"
        case .invalid: return "xmark.octagon.fill"
        }
    }

    private func componentColor(_ state: SystemComponentFact.State) -> Color {
        switch state {
        case .ready: return .green
        case .inactive: return .secondary
        case .outdated: return .orange
        case .missing, .invalid: return .red
        }
    }
}

private extension AppPage {
    var navigationLabel: String {
        switch self {
        case .overview: return "概览"
        case .subscriptions: return "来源"
        case .rules: return "分流与出口"
        case .dns: return "DNS"
        case .diagnostics: return "连接与诊断"
        case .core: return "内核配置"
        case .settings: return "网络与设置"
        }
    }
}

private extension ValidationIssue {
    var destinationPage: AppPage? {
        if dnsTab != nil { return .dns }
        switch objectType {
        case "steer", "local_proxy": return .core
        case "subscription": return .subscriptions
        case "node", "wireguard_tunnel", "route", "rule", "rule_set": return .rules
        default: return nil
        }
    }
}
