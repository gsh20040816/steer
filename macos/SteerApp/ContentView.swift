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
            PageView(model: model, navigation: model.navigation)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PendingChangesInset(model: model)
                }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                SubTabToolbarPicker(navigation: model.navigation)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                PrimaryToolbarActions(model: model)
            }
        }
        .modifier(DraftDialogModifier(model: model))
    }
}

private struct PrimaryToolbarActions: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(width: 16, height: 16)
            .opacity(model.isBusy ? 1 : 0)
            .accessibilityHidden(!model.isBusy)

        Toggle("Steer", isOn: Binding(
            get: { model.savedEnabled },
            set: { model.setEnabledAndApply($0) }
        ))
        .toggleStyle(.switch)
        .disabled(!model.canToggleEnabled)
        .help(model.enableToggleHelp)

        Button { model.refreshStatus() } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
        .help("刷新服务运行状态")
        .disabled(model.isBusy || model.pendingDraftAction != nil)
    }
}

private struct PendingChangesInset: View {
    @ObservedObject var model: AppModel

    private var showPendingBar: Bool {
        model.hasInitializedDraft && (
            model.isDirty || model.overviewLifecycle.pendingApply || model.draftSyntaxError != nil || (model.validation?.ok == false)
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

    private var summary: String {
        if model.draftSyntaxError != nil { return "配置存在格式错误，请修正后保存" }
        if let v = model.validation, !v.ok { return "配置校验发现 \(v.errors.count) 个错误" }
        if model.isDirty { return "有未保存的配置修改" }
        return "已保存配置尚未应用到运行环境"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: (model.draftSyntaxError != nil || model.validation?.ok == false) ? "exclamationmark.triangle.fill" : "circle.inset.filled")
                .foregroundStyle((model.draftSyntaxError != nil || model.validation?.ok == false) ? .orange : .accentColor)
            Text(summary)
                .font(.callout)
            Spacer()
            Button("变更详情") {
                model.refreshPendingDiffNow()
                showDiffSheet = true
            }
            .disabled(model.isBusy || model.draftSyntaxError != nil)
            Button("校验") { model.validate() }
                .disabled(model.isBusy || model.draftSyntaxError != nil)
            if model.canSaveDraft {
                Button("仅保存") { model.saveDraft() }
                    .disabled(model.isBusy)
            }
            if model.canSaveAndApplyDraft {
                Button("保存并应用") { model.saveAndApplyDraft() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                    .help(model.pendingDiffTooltip)
            } else if model.canApplySaved {
                Button("立即应用") { model.applySaved() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                    .help(model.pendingDiffTooltip)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .modifier(GlassSurfaceModifier(cornerRadius: 14))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .onAppear { model.schedulePendingDiffRefresh() }
        .onChange(of: model.rawJSON) { _ in model.schedulePendingDiffRefresh() }
        .onChange(of: model.overviewLifecycle.pendingApply) { _ in model.schedulePendingDiffRefresh() }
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
                        Label("当前配置与运行状态一致", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if diff.willRestart {
                        Label("应用将重启或重载 sing-box 核心", systemImage: "arrow.triangle.2.circlepath")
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
                if model.canSaveAndApplyDraft {
                    Button("保存并应用") {
                        dismiss()
                        model.saveAndApplyDraft()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                } else if model.canApplySaved {
                    Button("立即应用") {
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
        case .nodes:
            Picker("节点与路由", selection: $navigation.nodesSubTab) {
                ForEach(NodesSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .rules:
            Picker("规则与旁路", selection: $navigation.rulesSubTab) {
                ForEach(RulesSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        case .connections:
            Picker("连接与日志", selection: $navigation.connectionsSubTab) {
                ForEach(ConnectionsSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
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
        case .overview:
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
            set: { if let page = $0 { navigation.selectedPage = page } }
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
    case .nodes, .rules:
        SidebarDraftCountBadge(model: model, page: page)
    case .connections:
        SidebarConnectionsBadge()
    case .overview, .settings:
        EmptyView()
    }
}

private struct SidebarDraftCountBadge: View {
    @ObservedObject var model: AppModel
    let page: AppPage

    private var badge: Int {
        switch page {
        case .nodes: return model.nodeCount
        case .rules: return model.itemCount(for: "rules")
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
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct SidebarStatusFooter: View {
    @ObservedObject var model: AppModel

    private var statusColor: Color {
        if model.runtime.healthy && model.runtime.error.isEmpty { return .green }
        if model.runtime.generationID.isEmpty && model.runtime.error.isEmpty { return .secondary }
        return .orange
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
            case .nodes:
                NodesAndRoutesPage(model: model, navigation: navigation)
            case .rules:
                RulesAndRuleSetsPage(model: model, navigation: navigation)
            case .connections:
                ConnectionsAndLogsPage(model: model, navigation: navigation)
            case .settings:
                SettingsAndNetworkPage(model: model, navigation: navigation)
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

private struct NodesAndRoutesPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        LazyTabHost(activeTab: navigation.nodesSubTab, allTabs: NodesSubTab.allCases) { tab in
            switch tab {
            case .routes:
                DraftCollectionView(model: model, descriptor: .routes)
            case .nodes:
                DraftCollectionView(model: model, descriptor: .nodes)
            case .subscriptions:
                DraftCollectionView(model: model, descriptor: .subscriptions)
            case .wireguard:
                WireGuardPage(model: model)
            }
        }
        .onAppear {
            if navigation.nodesSubTab == .nodes {
                model.refreshSubscriptionNodes()
            }
        }
        .onChange(of: navigation.nodesSubTab) { newTab in
            if newTab == .nodes {
                model.refreshSubscriptionNodes()
            }
        }
    }
}

private struct RulesAndRuleSetsPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        LazyTabHost(activeTab: navigation.rulesSubTab, allTabs: RulesSubTab.allCases) { tab in
            switch tab {
            case .rules:
                DraftCollectionView(model: model, descriptor: .rules)
            case .ruleSets:
                DraftCollectionView(model: model, descriptor: .ruleSets)
            }
        }
    }
}

private struct ConnectionsAndLogsPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        LazyTabHost(activeTab: navigation.connectionsSubTab, allTabs: ConnectionsSubTab.allCases) { tab in
            switch tab {
            case .live:
                LiveConnectionsView(monitor: TelemetryMonitor.shared, model: model)
            case .diagnostics:
                DiagnosticsView(model: model)
            }
        }
    }
}

private struct SettingsAndNetworkPage: View {
    let model: AppModel
    @ObservedObject var navigation: AppNavigationState

    var body: some View {
        LazyTabHost(activeTab: navigation.settingsSubTab, allTabs: SettingsSubTab.allCases) { tab in
            switch tab {
            case .general:
                ConfigurationFormView(model: model)
            case .dns:
                DraftCollectionView(model: model, descriptor: .dns)
            case .proxies:
                DraftCollectionView(model: model, descriptor: .proxies)
            case .system:
                SystemView(model: model)
            case .raw:
                ConfigurationView(model: model)
            }
        }
    }
}

struct OverviewView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var monitor = TelemetryMonitor.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                kpiStrip

                GroupBox {
                    TelemetryOverviewCard(monitor: monitor)
                        .padding(4)
                } label: {
                    Label("实时吞吐与流量", systemImage: "waveform.path.ecg")
                        .font(.headline)
                }

                if !enabledSingleRoutes.isEmpty {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(enabledSingleRoutes.enumerated()), id: \.element.id) { index, route in
                                if index > 0 { Divider() }
                                activeRouteSwitchRow(route)
                            }
                        }
                        .padding(4)
                    } label: {
                        HStack(spacing: 8) {
                            Label("活跃路由与节点切换", systemImage: "arrow.left.arrow.right")
                                .font(.headline)
                            Spacer()
                            if monitor.available {
                                Button {
                                    testActiveRouteDelays()
                                } label: {
                                    if monitor.isTestingDelay {
                                        HStack(spacing: 4) {
                                            ProgressView().controlSize(.small)
                                            Text("测速中…")
                                        }
                                    } else {
                                        Label("实时测速", systemImage: "speedometer")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(monitor.isTestingDelay)
                                .help("通过运行中的 Clash API 实时测试活跃路由及候选节点延迟")
                            }
                        }
                    }
                }

                if let validation = model.validation, !validation.errors.isEmpty || !validation.warningGroups.isEmpty {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            if !validation.errors.isEmpty {
                                Label("发现 \(validation.errors.count) 个配置错误，请点击下方「校验」定位修复。", systemImage: "xmark.octagon.fill")
                                    .foregroundStyle(.red)
                            }
                            ForEach(validation.warningGroups) { group in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(warningGroupLabel(group)).font(.callout.weight(.medium))
                                        Text("\(group.count) 处涉及\(warningGroupScope(group))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let dest = group.destination {
                                        Button("查看") { model.navigateToDestination(dest) }
                                            .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(4)
                    } label: {
                        Label("配置提醒", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                    }
                }

                GroupBox {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(safeLastApplySummary)
                                .font(.callout)
                            Text("最近应用：\(localizedLastApplyTime)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("网络诊断") { model.navigateToDestination("diagnostics") }
                        Button("系统组件") { model.navigateToDestination("system") }
                    }
                    .padding(4)
                } label: {
                    Label("服务与系统", systemImage: "server.rack")
                        .font(.headline)
                }
            }
            .padding(20)
        }
        .onAppear {
            monitor.start()
            model.validateCleanInitialDraftIfNeeded()
        }
    }

    private var kpiStrip: some View {
        HStack(spacing: 12) {
            kpiCard(
                title: "运行状态",
                value: model.runtime.healthy ? "运行正常" : (model.runtime.generationID.isEmpty ? "已停止" : "异常"),
                accent: model.runtime.healthy ? .green : (model.runtime.generationID.isEmpty ? .secondary : .orange),
                symbol: model.runtime.healthy ? "checkmark.circle.fill" : "pause.circle"
            )
            kpiCard(
                title: "活跃连接",
                value: monitor.available ? "\(monitor.connections.count)" : "—",
                accent: .primary,
                symbol: "arrow.up.arrow.down.circle"
            )
            kpiCard(
                title: "路由 / 节点",
                value: "\(model.itemCount(for: "routes")) / \(model.nodeCount)",
                accent: .primary,
                symbol: "point.3.connected.trianglepath.dotted"
            )
            kpiCard(
                title: "分流规则",
                value: "\(model.itemCount(for: "rules"))",
                accent: .primary,
                symbol: "list.bullet.rectangle"
            )
        }
    }

    private func kpiCard(title: String, value: String, accent: Color, symbol: String) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private var enabledSingleRoutes: [DraftItem] {
        model.draftItems(for: "routes").filter { $0.enabled && $0.kind == "single" }
    }

    @ViewBuilder
    private func activeRouteSwitchRow(_ route: DraftItem) -> some View {
        let primaryGroup = "steer-route-\(route.identifier)"
        let udpGroup = "\(primaryGroup)-udp"
        let primaryProxy = monitor.proxies[primaryGroup]
        let udpProxy = monitor.proxies[udpGroup]
        let resolvedCaption = activeAutoResolvedCaption(primaryProxy: primaryProxy, udpProxy: udpProxy)

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(route.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let resolvedCaption {
                    Text(resolvedCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            if let primaryProxy, primaryProxy.all.count > 1 {
                Picker(route.title, selection: proxySelectionBinding(group: primaryGroup, proxy: primaryProxy)) {
                    if !primaryProxy.now.isEmpty, !primaryProxy.all.contains(primaryProxy.now) {
                        Text(memberOptionLabel(tag: primaryProxy.now)).tag(primaryProxy.now)
                    }
                    ForEach(primaryProxy.all, id: \.self) { tag in
                        Text(memberOptionLabel(tag: tag)).tag(tag)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 260)
            } else {
                HStack(spacing: 6) {
                    Text(singleRouteNodeSummary(route))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let ms = monitor.delayMS(for: primaryGroup) {
                        Text("\(ms) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(delayColor(ms))
                    }
                }
            }

            if let udpProxy, udpProxy.all.count > 1 {
                HStack(spacing: 6) {
                    Text("UDP")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("UDP", selection: proxySelectionBinding(group: udpGroup, proxy: udpProxy)) {
                        if !udpProxy.now.isEmpty, !udpProxy.all.contains(udpProxy.now) {
                            Text(memberOptionLabel(tag: udpProxy.now)).tag(udpProxy.now)
                        }
                        ForEach(udpProxy.all, id: \.self) { tag in
                            Text(memberOptionLabel(tag: tag)).tag(tag)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 240)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func memberOptionLabel(tag: String) -> String {
        let base = model.displayMemberName(forSelectorMemberTag: tag)
        if let ms = monitor.delayMS(for: tag) {
            return "\(base) · \(ms) ms"
        }
        return base
    }

    private func delayColor(_ ms: Int) -> Color {
        if ms <= 150 { return .green }
        if ms <= 350 { return .orange }
        return .red
    }

    private func testActiveRouteDelays() {
        var groups: [String] = []
        var targets: [String] = []
        for route in enabledSingleRoutes {
            let primaryGroup = "steer-route-\(route.identifier)"
            let udpGroup = "\(primaryGroup)-udp"
            if let p = monitor.proxies[primaryGroup], p.all.count > 1 {
                groups.append(primaryGroup)
            } else if monitor.proxies[primaryGroup] != nil {
                targets.append(primaryGroup)
            }
            if let u = monitor.proxies[udpGroup], u.all.count > 1 {
                groups.append(udpGroup)
            } else if monitor.proxies[udpGroup] != nil {
                targets.append(udpGroup)
            }
        }
        monitor.testRouteDelays(groups: groups, targets: targets)
    }

    private func proxySelectionBinding(group: String, proxy: TelemetryProxyInfo) -> Binding<String> {
        let current = !proxy.now.isEmpty ? proxy.now : (proxy.all.first ?? "")
        return Binding(
            get: { current },
            set: { newTarget in
                guard !newTarget.isEmpty, newTarget != current else { return }
                monitor.selectProxy(group: group, target: newTarget)
            }
        )
    }

    private func singleRouteNodeSummary(_ route: DraftItem) -> String {
        guard let object = model.draftItemObject(for: "routes", at: route.index) else {
            return route.detail.isEmpty ? "—" : route.detail
        }
        let primaryIDs = RouteNodePool.primaryNodeIDs(in: object)
        if primaryIDs.count == 1 {
            return model.nodeDisplayTitle(forID: primaryIDs[0])
        }
        return route.detail.isEmpty ? "—" : route.detail
    }

    private func activeAutoResolvedCaption(
        primaryProxy: TelemetryProxyInfo?,
        udpProxy: TelemetryProxyInfo?
    ) -> String? {
        var parts: [String] = []
        if let primaryProxy, primaryProxy.now.hasSuffix("-auto"),
           let resolved = monitor.proxies[primaryProxy.now]?.now, !resolved.isEmpty {
            parts.append("自动选优 → \(model.displayMemberName(forSelectorMemberTag: resolved))")
        }
        if let udpProxy, udpProxy.now.hasSuffix("-udp-auto"),
           let resolved = monitor.proxies[udpProxy.now]?.now, !resolved.isEmpty {
            parts.append("UDP 自动 → \(model.displayMemberName(forSelectorMemberTag: resolved))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var safeLastApplySummary: String {
        guard let result = model.runtime.lastApply?.result else { return "尚无应用记录" }
        if result.ok { return "已保存配置已生效" }
        if result.activated == true { return "运行配置已变更但应用未完成，请前往诊断排查" }
        return "上次应用失败，当前配置仍可重试"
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

struct ConfigurationView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("原始 JSON 配置", systemImage: "doc.plaintext")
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
        .padding(20)
    }
}

struct DraftCollectionDescriptor {
    let key: String
    let title: String
    let emptyMessage: String
    let addLabel: String
    let symbol: String
    var ordered: Bool { SteerUISpec.orderingPolicy(for: key) != nil }

    static let nodes = Self(key: "nodes", title: "节点库", emptyMessage: "尚未添加节点", addLabel: "添加节点", symbol: "point.3.connected.trianglepath.dotted")
    static let wireguard = Self(key:"wireguard_tunnels",title:"WireGuard 隧道",emptyMessage:"尚未添加隧道",addLabel:"添加隧道",symbol:"lock.shield")
    static let routes = Self(key: "routes", title: "路由", emptyMessage: "尚未添加路由", addLabel: "添加路由", symbol: "arrow.triangle.branch")
    static let dns = Self(key: "dns_profiles", title: "DNS Profile", emptyMessage: "尚未添加 DNS Profile", addLabel: "添加 Profile", symbol: "network")
    static let ruleSets = Self(key: "rule_sets", title: "远程规则集", emptyMessage: "尚未添加远程规则集", addLabel: "添加规则集", symbol: "tray.and.arrow.down")
    static let rules = Self(key: "rules", title: "顺序规则", emptyMessage: "尚未添加规则", addLabel: "添加规则", symbol: "list.number")
    static let subscriptions = Self(key: "subscriptions", title: "订阅", emptyMessage: "尚未添加订阅", addLabel: "添加订阅", symbol: "arrow.down.circle")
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
                Text(status.name?.isEmpty == false ? status.name! : "未命名订阅")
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

private struct DefaultRuleCard: View {
    let item: DraftItem
    let detail: String
    let isBusy: Bool
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("Default", systemImage: "pin.fill")
                    .font(.headline)
                Text(item.title)
                    .foregroundStyle(.secondary)
                Spacer()
                Label("始终启用 · 固定在最后", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                Button(action: edit) {
                    Label("编辑决策", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .disabled(isBusy)
            }
            Text(detail)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            Text("只能修改显示名称、DNS Profile 与路由")
                .font(.caption)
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
            let visible = allItems.filter { ($0.sourceSubscription ?? "_manual") == activeGroup }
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

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(descriptor.title, systemImage: descriptor.symbol)
                    .font(.headline)
                Text(descriptor.key == "nodes" ? "\(currentItems.count) / \(currentAllItems.count) 项" : "\(currentAllItems.count) 项")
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
                    .disabled(model.isBusy || model.isDirty || model.isBatchNodeProbeRunning || enabledVisibleIDs.isEmpty)
                }
                if descriptor.key == "subscriptions", let selectedItem {
                    Button("立即更新") { model.updateSubscription(selectedItem.identifier) }
                        .disabled(model.isBusy
                                  || model.subscriptionOperationInProgress(selectedItem.identifier)
                                  || model.subscriptionStatus(selectedItem.identifier)?.enabled == false)
                        .help(model.subscriptionStatus(selectedItem.identifier)?.enabled == false
                              ? "已停用的订阅不能更新；请先启用并保存"
                              : "更新已保存的节点列表，不改变当前运行配置")
                }
                Button { addItem() } label: {
                    Label(descriptor.addLabel, systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy || model.draftSyntaxError != nil)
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
                        Text("请先在“网络与设置 → 原始 JSON”中修复后再继续。")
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
                        Button("编辑") { edit(item) }
                        if !isSystemRoute(item) && !isDefaultRule(item) {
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
                    detail: runtimeDetail(defaultRule),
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
                        Label("从上到下严格匹配；Default 必须位于最后。", systemImage: "info.circle")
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
                 ? "此操作只修改工作副本；保存后，这个订阅的节点也会一并删除。"
                 : "此操作只修改工作副本，应用前仍可重新载入系统配置。")
        }
    }

    private func nodeTable(items: [DraftItem], isSubscriptionNodeGroup: Bool) -> some View {
        VStack(spacing: 0) {
            nodeListHeader(isSubscriptionNodeGroup: isSubscriptionNodeGroup)
            Divider()
            collectionList(items: items) { item in
                nodeListRow(item, isSubscriptionNodeGroup: isSubscriptionNodeGroup)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
    private var nodeNameWidth: CGFloat { 128 }
    private var nodeKindWidth: CGFloat { 96 }
    private var nodeProbeWidth: CGFloat { 136 }
    private var nodeActionsWidth: CGFloat { 76 }
    private var nodeOrderWidth: CGFloat { 58 }

    private var standardStatusWidth: CGFloat { 44 }
    private var standardNameWidth: CGFloat { 172 }
    private var standardKindWidth: CGFloat { 96 }
    private var standardOrderWidth: CGFloat { 58 }
    private var standardActionsWidth: CGFloat {
        switch descriptor.key {
        case "routes": return 148
        case "subscriptions": return 76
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
            headerLabel("状态", width: standardStatusWidth)
            headerLabel("名称", width: standardNameWidth, alignment: .leading)
            headerLabel("类型", width: standardKindWidth, alignment: .leading)
            headerLabel("操作", width: standardActionsWidth, alignment: .leading)
            headerLabel("详情", alignment: .leading)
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
            nameCell(item).frame(width: standardNameWidth, alignment: .leading)
            kindCell(item).frame(width: standardKindWidth, alignment: .leading)
            collectionActions(item).frame(width: standardActionsWidth, alignment: .leading)
            detailCell(item).frame(maxWidth: .infinity, alignment: .leading)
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

    private func kindLabel(_ item: DraftItem) -> String {
        if descriptor.key == "routes", item.kind.caseInsensitiveCompare("block") == .orderedSame {
            return "REJECT"
        }
        if descriptor.key == "rule_sets" {
            if item.kind.caseInsensitiveCompare("binary") == .orderedSame { return "SRS" }
            if item.kind.caseInsensitiveCompare("source") == .orderedSame { return "JSON" }
        }
        if descriptor.key == "subscriptions" {
            if item.kind.caseInsensitiveCompare("policy") == .orderedSame { return "完整策略" }
            return "仅节点"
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
        if item.subscriptionOwned || isRequiredDirect(item) {
            Label(item.enabled ? "启用" : "停用", systemImage: "lock.fill")
                .labelStyle(.iconOnly)
                .foregroundStyle(item.enabled ? Color.green : Color.secondary)
                .help(item.subscriptionOwned
                      ? SteerUISpec.subscriptionNodeMessage("read_only_note")
                      : "系统直连路由始终启用")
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
                .id("\(item.id):enabled")
        }
    }

    private func nameCell(_ item: DraftItem) -> some View {
        HStack(spacing: 6) {
            Text(item.title)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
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
            Text(detail)
                .font(.callout.monospaced())
                .lineLimit(descriptor.key == "rules" ? 3 : 1)
                .foregroundStyle(.secondary)
                .help(detail)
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
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(model.subscriptionOperationInProgress(item.identifier)
                          || model.subscriptionStatus(item.identifier)?.enabled == false)
                .help(model.subscriptionStatus(item.identifier)?.enabled == false
                      ? "已停用的订阅不能更新"
                      : "更新已保存的节点列表，不改变当前运行配置")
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
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                if !isSystemRoute(item) && !isDefaultRule(item) {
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
        if let policy = status.policySummary { parts.append(policy) }
        parts.append(status.stateLabel)
        if !status.stale.isEmpty { parts.append("\(status.stale.count) 失效") }
        if let failure = status.lastFailure { parts.append("失败：\(failure.summary)") }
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
                LabeledContent("运行状态", value: model.runtime.healthy ? "正常" : (model.runtime.generationID.isEmpty ? "未运行" : "异常"))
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
                Button("刷新日志") { model.refreshLogs() }
                    .disabled(model.isBusy)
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
        case "INVALID_SUBSCRIPTION_URL": return "订阅地址必须是有效的 HTTP 或 HTTPS URL"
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
        if model.systemComponentsNeedRepair { return "安装不完整" }
        return model.systemComponentsInstalled ? "已安装并就绪" : "未安装"
    }

    private var statusSymbol: String {
        if model.systemComponentsUpdateAvailable { return "arrow.down.circle.fill" }
        if model.systemComponentsNeedRepair { return "wrench.and.screwdriver.fill" }
        return model.systemComponentsInstalled ? "checkmark.seal.fill" : "shippingbox"
    }

    private var statusColor: Color {
        model.systemComponentsInstalled && !model.systemComponentsUpdateAvailable ? .green : .orange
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

            Section("版本与规则数据") {
                LabeledContent("Steer 版本", value: model.versions.helper)
                LabeledContent("sing-box 核心", value: model.versions.singBox)
                LabeledContent("规则数据", value: {
                    let count = model.versions.geoRuleCount.map { " · \($0.formatted()) 条规则" } ?? ""
                    return "\(model.versions.geoVersion)\(count)"
                }())
                LabeledContent("GeoSite / GeoIP", value: "\(model.geositeNames.count.formatted()) / \(model.geoipNames.count.formatted())")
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
                    pathRow("规则数据", paths.geoDataDirectory)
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
        case .nodes: return "节点与路由"
        case .rules: return "规则与旁路"
        case .connections: return "连接与日志"
        case .settings: return "网络与设置"
        }
    }
}

private extension ValidationIssue {
    var destinationPage: AppPage? {
        switch objectType {
        case "steer", "bootstrap", "dns_profile", "local_proxy": return .settings
        case "node", "wireguard_tunnel", "route", "subscription": return .nodes
        case "rule", "rule_set": return .rules
        default: return nil
        }
    }
}
