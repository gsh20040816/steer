// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import NetworkExtension
import SwiftUI

@MainActor
final class AppTerminationController {
    private let disconnectVPN: () async throws -> Void
    private(set) var isDisconnecting = false

    init(disconnectVPN: @escaping () async throws -> Void = {
        try await NEBackendClient().disconnectTunnelSession(pauseOnDemand: true, forAppQuit: true)
    }) {
        self.disconnectVPN = disconnectVPN
    }

    @discardableResult
    func begin(completion: @escaping (Error?) -> Void) -> Bool {
        guard !isDisconnecting else { return false }
        isDisconnecting = true
        Task {
            do {
                try await disconnectVPN()
                completion(nil)
            } catch {
                isDisconnecting = false
                completion(error)
            }
        }
        return true
    }
}

@MainActor
final class SteerAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var earlyURLs: [URL] = []
    private let terminationController = AppTerminationController()
    private var subscriptionTask: Task<Void, Never>?
    private var hotSwapSignalSource: DispatchSourceSignal?
    private var hotSwapRequested = false
    private var vpnStatusObserver: NSObjectProtocol?

    static func localDevHotSwapEnabled(in bundle: Bundle = .main) -> Bool {
        if let flag = bundle.object(forInfoDictionaryKey: "SteerLocalDevHotSwap") as? Bool {
            return flag
        }
        if let text = bundle.object(forInfoDictionaryKey: "SteerLocalDevHotSwap") as? String {
            return text.caseInsensitiveCompare("YES") == .orderedSame || text == "1"
        }
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Self.localDevHotSwapEnabled() else { return }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      !self.terminationController.isDisconnecting,
                      self.model?.pendingDraftAction == nil else { return }
                self.hotSwapRequested = true
                NSApplication.shared.terminate(nil)
                // Always clear immediately after synchronous terminate(nil) returns so
                // a modal session blocking applicationShouldTerminate never leaks the flag.
                self.hotSwapRequested = false
            }
        }
        source.resume()
        hotSwapSignalSource = source
    }

    func attach(model: AppModel) {
        self.model = model
        DatabaseUpdates.shared.start(model: model)
        HomebrewUpdates.shared.start()
        if vpnStatusObserver == nil {
            vpnStatusObserver = NotificationCenter.default.addObserver(
                forName: .NEVPNStatusDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard NEBackendClient.consumeSteerVPNStatusChange(notification) != nil else { return }
                Task { @MainActor [weak self] in
                    self?.model?.handleExternalVPNStatusChange()
                }
            }
        }
        if subscriptionTask == nil {
            subscriptionTask = Task {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                while !Task.isCancelled {
                    try? await NEBackendClient().updateDueSubscriptions()
                    try? await Task.sleep(nanoseconds: 300_000_000_000)
                }
            }
        }
        if !earlyURLs.isEmpty {
            let pending = earlyURLs
            earlyURLs.removeAll()
            for url in pending {
                model.handleIncomingURL(url)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard let model else {
            earlyURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            model.handleIncomingURL(url)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Consume hot-swap intent immediately at entry so any cancellation path
        // (busy, pending guard, or user clicking Cancel) never leaks into a later Cmd+Q.
        let skipDisconnect = hotSwapRequested || OnDemandStore.shared.shouldKeepActiveOnQuit
        hotSwapRequested = false

        guard let model else { return finishTermination(sender, skipDisconnect: skipDisconnect) }
        guard !model.isBusy, !OnDemandStore.shared.isApplying else {
            model.message = "当前操作尚未完成，已取消退出"
            return .terminateCancel
        }
        guard model.pendingDraftAction == nil else { return .terminateCancel }
        guard model.isDirty else { return finishTermination(sender, skipDisconnect: skipDisconnect) }
        guard model.beginTerminationGuard(reply: { [weak self] allow in
            guard allow else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            guard let self else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            if skipDisconnect {
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                _ = self.disconnectVPNBeforeTermination(sender)
            }
        }) else {
            return .terminateCancel
        }

        sender.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = model.draftGuardTitle
        alert.informativeText = model.draftGuardExplanation
        let saveButton = alert.addButton(withTitle: "保存")
        saveButton.isEnabled = model.canSaveForPendingDraftAction
        alert.addButton(withTitle: "丢弃")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            model.resolveDraftGuard(.save)
        case .alertSecondButtonReturn:
            DispatchQueue.main.async { model.resolveDraftGuard(.discard) }
        default:
            DispatchQueue.main.async { model.resolveDraftGuard(.cancel) }
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication, skipDisconnect: Bool) -> NSApplication.TerminateReply {
        if skipDisconnect {
            return .terminateNow
        }
        return disconnectVPNBeforeTermination(sender)
    }

    private func disconnectVPNBeforeTermination(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationController.begin(completion: { [weak self] error in
            if let error {
                self?.model?.message = "退出前未能完全断开 Steer VPN，已取消退出：\(error.localizedDescription)"
                sender.activate(ignoringOtherApps: true)
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            sender.reply(toApplicationShouldTerminate: true)
        }) {
            model?.message = "正在完全断开 Steer VPN；断开后自动退出…"
        }
        return .terminateLater
    }
}

@main
@MainActor
struct SteerApp: App {
    @NSApplicationDelegateAdaptor(SteerAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Steer", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 1_080, minHeight: 700)
                .onAppear { appDelegate.attach(model: model) }
                .task { model.loadInitialState() }
                .onOpenURL { url in
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    model.handleIncomingURL(url)
                }
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "*"))
        .defaultSize(width: 1_180, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { HomebrewUpdates.shared.check(manual: true) }
                Divider()
                Button("校验配置") { model.validate() }
                    .keyboardShortcut("v", modifiers: [.command, .option])
            }
        }
        MenuBarExtra("Steer", systemImage: model.runtime.healthy ? "checkmark.shield" : "shield") {
            MenuBarContent(model: model)
                .onAppear { appDelegate.attach(model: model) }
        }
    }
}

private struct MenuBarContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.isRunning ? "断开 Steer" : "连接 Steer") {
            model.setEnabledAndApply(!model.isRunning)
        }
        .disabled(!model.canToggleEnabled)
        if !model.operationErrorDetail.isEmpty {
            let singleLine = model.operationErrorDetail
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            let preview = singleLine.count > 42
                ? String(singleLine.prefix(42)) + "…"
                : singleLine
            Button("失败：\(preview)") {
                openWindow(id: "main")
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
        Divider()
        DraftActionButtons(model: model)
        Button("刷新状态") { model.refreshStatus() }
            .disabled(model.isBusy || model.pendingDraftAction != nil)
        Divider()
        Button("打开 Steer") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("检查更新…") { HomebrewUpdates.shared.check(manual: true) }
        Button("退出") { NSApplication.shared.terminate(nil) }
    }
}
