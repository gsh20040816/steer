// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Darwin
import NetworkExtension
#if canImport(SteerShared)
import SteerShared
#endif

// Bookmarks stay in the user's app preferences. Only an opaque reference is
// saved in the configuration shared with the privileged tunnel provider.
enum LocalSourceFile {
    static let prefix = "steer-local:"
    static let limit = 16 << 20

    enum Failure: LocalizedError {
        case unavailable, oversized, invalidText
        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法读取本地文件，请编辑来源并重新选择文件。"
            case .oversized: return "文件不能超过 16 MiB。"
            case .invalidText: return "请选择非空的 UTF-8 文本文件。"
            }
        }
    }

    static func isLocal(_ address: String) -> Bool {
        address.hasPrefix(prefix) && address.utf8.count == prefix.utf8.count + 32 &&
            address.dropFirst(prefix.count).allSatisfy { "0123456789abcdef".contains($0) }
    }

    static func register(_ url: URL, defaults: UserDefaults = .standard) throws -> String {
        guard url.isFileURL, let bookmark = try? url.bookmarkData(options: .minimalBookmark) else {
            throw Failure.unavailable
        }
        let token = prefix + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        defaults.set(["bookmark": bookmark, "name": url.lastPathComponent], forKey: token)
        return token
    }

    static func name(_ token: String, defaults: UserDefaults = .standard) -> String? {
        guard isLocal(token) else { return nil }
        return defaults.dictionary(forKey: token)?["name"] as? String
    }

    static func read(_ token: String, defaults: UserDefaults = .standard) throws -> String {
        var stale = false
        guard isLocal(token),
              let data = defaults.dictionary(forKey: token)?["bookmark"] as? Data,
              let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.isFileURL else { throw Failure.unavailable }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
        guard info.st_size <= limit else { throw Failure.oversized }
        var bytes = Data()
        do {
            while bytes.count <= limit, let chunk = try file.read(upToCount: min(65536, limit + 1 - bytes.count)),
                  !chunk.isEmpty { bytes.append(chunk) }
        } catch { throw Failure.unavailable }
        guard bytes.count <= limit else { throw Failure.oversized }
        guard !bytes.isEmpty, !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            throw Failure.invalidText
        }
        return text
    }
}

struct NEBackendClient: BackendClient {
    let paths: NEStoragePaths

    init(paths: NEStoragePaths = .shared) {
        self.paths = paths
    }

    private struct EmptyPayload: Decodable {}

    private struct CoreResponseEnvelope<Payload: Decodable>: Decodable {
        let ok: Bool
        let saved: Bool?
        let applied: Bool?
        let revision: String?
        let status: RuntimeStatus?
        let validation: ValidationResult?
        let applyResult: RuntimeApplyResult?
        let telemetry: TelemetrySnapshot?
        let prepare: NEPreparePayload?
        let payload: Payload?
        let errorCode: String?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case ok, saved, applied, revision, status, validation, telemetry, prepare, payload, error
            case applyResult = "apply_result"
            case errorCode = "error_code"
        }
    }

    // MARK: - System / VPN Profile Lifecycle

    func componentStatus() async -> SystemComponentsStatus {
        let fm = FileManager.default
        var facts: [SystemComponentFact] = []

        let plugInURL = Bundle.main.bundleURL.appendingPathComponent(SteerConstants.systemExtensionPath, isDirectory: true)
        facts.append(Self.extensionFact(at: plugInURL, packaged: Bundle.main.bundleURL.pathExtension == "app"))

        if Bundle.main.bundleURL.pathExtension == "app", facts.first?.ready == true {
            facts.append(await TunnelActivation.status())
        }
        // User container & config.json are retained user data, not removable system components.
        let rootExists = fm.fileExists(atPath: paths.rootDirectory)
        facts.append(SystemComponentFact(
            id: "app_group",
            label: "App Group 共享容器",
            path: paths.rootDirectory,
            state: rootExists ? .ready : .inactive,
            detail: rootExists ? "就绪" : "首次保存时自动初始化",
            requiredForInstallation: false
        ))

        let configExists = fm.isReadableFile(atPath: paths.configPath)
        facts.append(SystemComponentFact(
            id: "config",
            label: "系统配置文件",
            path: paths.configPath,
            state: configExists ? .ready : .inactive,
            detail: configExists ? "已保留" : "待初始化",
            requiredForInstallation: false
        ))

        let hasLegacyArtifacts = await hasLegacyLaunchDaemonArtifacts()
        if hasLegacyArtifacts {
            facts.append(SystemComponentFact(
                id: "legacy_launchdaemon",
                label: "旧版 LaunchDaemon 守护服务",
                path: "/Library/LaunchDaemons/com.steer.steer.plist",
                state: .outdated,
                detail: "检测到旧版守护进程；点击更新或卸载系统组件以清理旧服务",
                requiredForInstallation: false
            ))
        }

        let manager: NETunnelProviderManager?
        do {
            manager = try await Self.loadTunnelManager()
        } catch {
            manager = nil
            if Bundle.main.bundleURL.pathExtension == "app" {
                facts.append(SystemComponentFact(id: "vpn_read", label: "读取系统 VPN 配置",
                    path: SteerConstants.tunnelBundleIdentifier, state: .invalid,
                    detail: "无法读取系统 VPN 配置", requiredForInstallation: false))
            }
        }
        if let manager {
            let enabled = manager.isEnabled
            facts.append(SystemComponentFact(
                id: "vpn_profile",
                label: "系统 Network Extension 配置",
                path: SteerConstants.tunnelBundleIdentifier,
                state: enabled ? .ready : .inactive,
                detail: enabled ? "已授权并启用" : "已在系统设置中停用",
                requiredForInstallation: false
            ))
            facts.append(SystemComponentFact(
                id: "tunnel_session",
                label: "Packet Tunnel 会话",
                path: SteerConstants.vpnLocalizedDescription,
                state: enabled && manager.connection.status == .invalid ? .invalid :
                    (manager.connection.status == .connected ? .ready : .inactive),
                detail: Self.describeVPNStatus(manager.connection.status),
                requiredForInstallation: false
            ))
        } else if !facts.contains(where: { $0.id == "vpn_read" }) {
            facts.append(SystemComponentFact(
                id: "vpn_profile",
                label: "系统 Network Extension 配置",
                path: SteerConstants.tunnelBundleIdentifier,
                state: .inactive,
                detail: "首次启用时自动添加到系统 VPN 设置",
                requiredForInstallation: false
            ))
        }

        let hasArtifacts = (manager != nil) || hasLegacyArtifacts || facts.contains { $0.id == "system_extension" && ($0.ready || $0.state == .outdated) }
        return SystemComponentsStatus(
            facts: facts,
            embeddedInstallerAvailable: facts.first(where: { $0.id == "ne_extension" })?.ready == true,
            embeddedUninstallerAvailable: true,
            hasInstalledArtifacts: hasArtifacts
        )
    }

    static func extensionFact(at url: URL?, packaged: Bool) -> SystemComponentFact {
        let state: SystemComponentFact.State
        let detail: String
        if !packaged {
            state = .ready
            detail = "内嵌核心就绪（开发模式）"
        } else if let url, FileManager.default.fileExists(atPath: url.path) {
            let bundle = Bundle(url: url)
            let valid = bundle?.bundleIdentifier == SteerConstants.tunnelBundleIdentifier &&
                bundle?.executableURL.map { FileManager.default.isExecutableFile(atPath: $0.path) } == true
            state = valid ? .ready : .invalid
            detail = valid ? "已内嵌" : "VPN 扩展损坏，请重新安装 Steer"
        } else {
            state = .missing
            detail = "缺少 VPN 扩展，请重新安装 Steer"
        }
        return SystemComponentFact(id: "ne_extension", label: "Packet Tunnel 扩展包",
                                   path: url?.path ?? SteerConstants.systemExtensionPath,
                                   state: state, detail: detail)
    }

    func installSystemComponents() async throws {
        try paths.prepareContainerAndSeedGeoData()
        // Import legacy configuration/state into the App Group before removing any legacy LaunchDaemon.
        _ = try await loadConfiguration()
        if await hasLegacyLaunchDaemonArtifacts() {
            try await Self.cleanupLegacyLaunchDaemons(removeUserData: false)
        }
        _ = try await Self.ensureTunnelManager()
        await OnDemandStore.shared.syncSnapshotNow(client: self)
    }

    func disconnectTunnelSession(
        timeout: TimeInterval = 10.0,
        pauseOnDemand: Bool = true,
        forAppQuit: Bool = false
    ) async throws {
        guard let manager = try await Self.loadTunnelManager(forceReload: true) else { return }
        if pauseOnDemand && manager.isOnDemandEnabled {
            try await Self.pauseManagerOnDemand(manager, forAppQuit: forAppQuit)
        }
        let status = manager.connection.status
        if status == .disconnected || status == .invalid { return }

        manager.connection.stopVPNTunnel()
        let stopped = await Self.waitForVPNStatus(
            manager: manager,
            target: .disconnected,
            timeout: timeout
        )
        let finalStatus = manager.connection.status
        guard stopped || finalStatus == .disconnected || finalStatus == .invalid else {
            throw BackendClientError.processFailed("等待 Network Extension 隧道完全断开超时")
        }
    }

    func uninstallSystemComponents(removeUserData: Bool) async throws {
        if let manager = try await Self.loadTunnelManager(forceReload: true) {
            let wasOnDemand = manager.isOnDemandEnabled
            let previousRules = manager.onDemandRules
            if wasOnDemand {
                manager.isOnDemandEnabled = false
                try? await manager.saveToPreferences()
            }
            if manager.connection.status != .disconnected && manager.connection.status != .invalid {
                manager.connection.stopVPNTunnel()
                let stopped = await Self.waitForVPNStatus(manager: manager, target: .disconnected, timeout: 8.0)
                if !stopped && manager.connection.status != .disconnected && manager.connection.status != .invalid {
                    if wasOnDemand {
                        manager.isOnDemandEnabled = true
                        manager.onDemandRules = previousRules
                        try? await manager.saveToPreferences()
                    }
                    throw BackendClientError.processFailed("等待 Network Extension 隧道停止超时，已取消卸载")
                }
            }
            // Clear root-container credentials/data while the system extension XPC is still live.
            if removeUserData {
                try await TunnelClient.purgeUserData(ignoreMissingService: true)
            } else {
                try await TunnelClient.clearOnDemand(ignoreMissingService: true)
            }
            try await manager.removeFromPreferences()
            Self.tunnelManagerCache.update(nil)
        } else {
            if removeUserData {
                try await TunnelClient.purgeUserData(ignoreMissingService: true)
            } else {
                try await TunnelClient.clearOnDemand(ignoreMissingService: true)
            }
        }
        await MainActor.run { OnDemandStore.shared.resetForUninstall(removeUserData: removeUserData) }
        var deactivateError: Error?
        do {
            try await TunnelActivation.deactivate()
        } catch {
            deactivateError = error
        }
        if await hasLegacyLaunchDaemonArtifacts() {
            try await Self.cleanupLegacyLaunchDaemons(removeUserData: removeUserData)
        }
        if removeUserData {
            let fm = FileManager.default
            for path in [
                (paths.configPath as NSString).deletingLastPathComponent,
                paths.stateDirectory,
                paths.runDirectory,
                paths.geoDataDirectory,
            ] {
                try? fm.removeItem(atPath: path)
            }
        }
        if let deactivateError {
            throw deactivateError
        }
    }

    // MARK: - Configuration & Apply

    func validate(document: String) async throws -> ValidationResult {
        var req = NEOperationRequest(operation: "validate", paths: paths)
        req.document = document
        let response = try await invokeCore(req)
        guard let validation = response.validation else {
            throw BackendClientError.processFailed(response.error ?? "配置校验失败")
        }
        return validation
    }

    func loadConfiguration() async throws -> ConfigurationSnapshot {
        try paths.prepareContainerAndSeedGeoData()
        struct SnapshotPayload: Decodable {
            let document: String
            let revision: String
        }
        let decoded = try await invokePayload(
            NEOperationRequest(operation: "load-config", paths: paths),
            as: SnapshotPayload.self,
            fallbackError: "读取配置失败"
        )
        return ConfigurationSnapshot(document: decoded.document, revision: decoded.revision)
    }

    func save(document: String, expectedRevision: String) async throws -> SaveOutcome {
        try paths.prepareContainerAndSeedGeoData()
        var req = NEOperationRequest(operation: "save", paths: paths)
        req.document = document
        req.expectedRevision = expectedRevision
        let response = try await invokeCore(req)
        if let validation = response.validation, !validation.ok {
            throw BackendClientError.validationFailed(validation)
        }
        if response.errorCode == SteerConstants.errorRevisionConflict {
            guard let rev = response.revision, !rev.isEmpty else {
                throw BackendClientError.invalidResponse
            }
            throw BackendClientError.revisionConflict(currentRevision: rev)
        }
        guard response.ok, response.saved == true,
              let rev = response.revision, !rev.isEmpty,
              let validation = response.validation else {
            throw BackendClientError.processFailed(response.error ?? "配置保存失败")
        }
        await OnDemandStore.shared.syncSnapshotNow(client: self)
        return SaveOutcome(revision: rev, validation: validation)
    }

    func apply(document: String, expectedRevision: String) async throws -> ApplyOutcome {
        try paths.prepareContainerAndSeedGeoData()
        let tunnelConnected = (try? await Self.loadTunnelManager())?.connection.status == .connected
        var req = NEOperationRequest(operation: "prepare-apply", paths: paths)
        req.document = document
        req.expectedRevision = expectedRevision
        req.tunnelConnected = tunnelConnected
        let response = try await invokeCore(req)
        if let validation = response.validation, !validation.ok {
            throw BackendClientError.validationFailed(validation)
        }
        if response.errorCode == SteerConstants.errorRevisionConflict {
            guard let rev = response.revision, !rev.isEmpty else {
                throw BackendClientError.invalidResponse
            }
            throw BackendClientError.revisionConflict(currentRevision: rev)
        }
        guard response.saved == true, let revision = response.revision, !revision.isEmpty else {
            throw BackendClientError.processFailed(response.error ?? "配置未保存")
        }
        guard response.ok, let prepare = response.prepare else {
            let currentStatus = await fallbackStatus(defaultError: response.error ?? "准备运行配置失败")
            return ApplyOutcome(
                status: currentStatus,
                applied: false,
                revision: revision,
                error: response.error ?? "准备运行配置失败",
                validation: response.validation,
                applyResult: response.applyResult
            )
        }
        return try await activatePreparedConfiguration(
            prepare: prepare,
            revision: revision,
            validation: response.validation
        )
    }

    func setEnabled(_ enabled: Bool) async throws -> (ApplyOutcome, ConfigurationSnapshot) {
        try paths.prepareContainerAndSeedGeoData()
        var req = NEOperationRequest(operation: "prepare-set-enabled", paths: paths)
        req.enabled = enabled
        let response = try await invokeCore(req)
        if let validation = response.validation, !validation.ok {
            throw BackendClientError.validationFailed(validation)
        }
        guard response.saved == true,
              let revision = response.revision,
              !revision.isEmpty else {
            throw BackendClientError.processFailed(response.error ?? "启用状态未保存")
        }
        let document: String
        if let doc = response.prepare?.configDocument, !doc.isEmpty {
            document = doc
        } else {
            document = try await loadConfiguration().document
        }
        let snapshot = ConfigurationSnapshot(document: document, revision: revision)

        guard response.ok, let prepare = response.prepare else {
            let currentStatus = await fallbackStatus(defaultError: response.error ?? "准备运行配置失败")
            let failedOutcome = ApplyOutcome(
                status: currentStatus,
                applied: false,
                revision: revision,
                error: response.error ?? "准备运行配置失败",
                validation: response.validation,
                applyResult: response.applyResult
            )
            return (failedOutcome, snapshot)
        }

        let outcome = try await activatePreparedConfiguration(
            prepare: prepare,
            revision: revision,
            validation: response.validation
        )
        return (outcome, snapshot)
    }

    private func activatePreparedConfiguration(
        prepare: NEPreparePayload,
        revision: String,
        validation: ValidationResult?
    ) async throws -> ApplyOutcome {
        if !prepare.enabled {
            do {
                if let manager = try await Self.loadTunnelManager(forceReload: true) {
                    if manager.isOnDemandEnabled {
                        try await Self.pauseManagerOnDemand(manager, forAppQuit: false)
                    }
                    let currentStatus = manager.connection.status
                    if currentStatus != .disconnected && currentStatus != .invalid {
                        manager.connection.stopVPNTunnel()
                        let stopped = await Self.waitForVPNStatus(manager: manager, target: .disconnected, timeout: 8.0)
                        let finalStatus = manager.connection.status
                        if !stopped && finalStatus != .disconnected && finalStatus != .invalid {
                            return await recordFailedApply(
                                tunnelConnected: finalStatus == .connected,
                                errorMessage: "等待 Network Extension 隧道停止超时",
                                revision: revision,
                                validation: validation
                            )
                        }
                    }
                    // Reconcile any deferred capturePrivate flag changes now that the tunnel is stopped.
                    if let prepOD = try? await invokeCore(NEOperationRequest(operation: "prepare-ondemand", paths: paths)),
                       let capture = prepOD.prepare?.networkSettings?.capturePrivateRules,
                       let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
                       (proto.excludeLocalNetworks != !capture || proto.enforceRoutes != capture) {
                        proto.excludeLocalNetworks = !capture
                        proto.enforceRoutes = capture
                        manager.protocolConfiguration = proto
                        try? await manager.saveToPreferences()
                        try? await manager.loadFromPreferences()
                        Self.tunnelManagerCache.update(manager)
                    }
                }
            } catch {
                return await recordFailedApply(
                    errorMessage: "读取系统 VPN 状态失败：\(error.localizedDescription)",
                    revision: revision,
                    validation: validation
                )
            }

            var recReq = NEOperationRequest(operation: "record-apply", paths: paths)
            recReq.applied = true
            recReq.restarted = false
            recReq.tunnelConnected = false
            let recorded = try await invokeCore(recReq)
            let st = await resolveStatus(recorded.status, defaultError: "")
            return ApplyOutcome(
                status: st,
                applied: true,
                revision: revision,
                error: "",
                validation: validation,
                applyResult: recorded.applyResult
            )
        }

        if await hasLegacyLaunchDaemonArtifacts() {
            return await recordFailedApply(
                candidateDir: prepare.candidateGeneration,
                errorMessage: "检测到旧版 LaunchDaemon 守护服务仍未移除；请先在「系统」页面点击安装/更新组件以清理旧服务，避免双隧道冲突。",
                revision: revision,
                validation: validation
            )
        }

        let manager: NETunnelProviderManager
        do {
            manager = try await Self.ensureTunnelManager(capturePrivate: prepare.networkSettings?.capturePrivateRules == true)
        } catch {
            return await recordFailedApply(
                candidateDir: prepare.candidateGeneration,
                errorMessage: error.localizedDescription,
                revision: revision,
                validation: validation
            )
        }

        if manager.connection.status == .connected,
           let session = manager.connection as? NETunnelProviderSession {
            do {
                var reloadReq = NEOperationRequest(operation: "reload", paths: paths)
                reloadReq.id = try await TunnelClient.stage(paths, digest: prepare.intentDigest).token
                reloadReq.unchanged = prepare.unchanged
                let replyData = try await Self.sendMessage(reloadReq, over: session)
                let reply = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: replyData)
                if reply.ok && reply.applied == true {
                    try await confirm(prepare, restarted: !prepare.unchanged)
                    await OnDemandStore.shared.syncSnapshotNow(client: self)
                }
                let st = await resolveStatus(reply.status, defaultError: reply.error ?? "")
                return ApplyOutcome(
                    status: st,
                    applied: reply.ok && (reply.applied ?? false),
                    revision: revision,
                    error: reply.error ?? "",
                    validation: validation,
                    applyResult: reply.applyResult,
                    updatedDocument: prepare.configDocument
                )
            } catch {
                // Only fall through to a cold tunnel start if the session actually disconnected;
                // never tear down a live tunnel or clobber state when an IPC call merely timed out.
                if manager.connection.status == .connected {
                    let st = await fallbackStatus(defaultError: error.localizedDescription)
                    return ApplyOutcome(
                        status: st,
                        applied: false,
                        revision: revision,
                        error: error.localizedDescription,
                        validation: validation,
                        applyResult: nil,
                        updatedDocument: prepare.configDocument
                    )
                }
            }
        }

        // If the user explicitly starts Steer manually while On-Demand is active and disconnected,
        // pause On-Demand first so a matching NEOnDemandRuleDisconnect cannot immediately abort the session.
        if manager.isOnDemandEnabled {
            try? await Self.pauseManagerOnDemand(manager, forAppQuit: false)
        }

        let selection: Data?
        do {
            let staged = try await TunnelClient.stage(paths, digest: prepare.intentDigest, starting: true)
            selection = staged.selection
            try manager.connection.startVPNTunnel(options: [SteerConstants.candidateOptionKey: staged.token as NSString])
        } catch {
            return await recordFailedApply(
                candidateDir: prepare.candidateGeneration,
                restarted: true,
                errorMessage: error.localizedDescription,
                revision: revision,
                validation: validation
            )
        }

        let connected = await Self.waitForVPNStatus(manager: manager, target: .connected, timeout: 15.0)
        if !connected {
            manager.connection.stopVPNTunnel()
            _ = await Self.waitForVPNStatus(manager: manager, target: .disconnected, timeout: 3.0)
            let tunnelErr = await Self.lastDisconnectMessage(for: manager) ?? "Network Extension 隧道未能建立连接"
            return await recordFailedApply(
                candidateDir: prepare.candidateGeneration,
                restarted: true,
                errorMessage: tunnelErr,
                revision: revision,
                validation: validation
            )
        }

        try await confirm(prepare, restarted: true)
        UserDefaults.standard.set(true, forKey: "tunnel.cacheImported")
        if let selection {
            let store = NextExitStore(paths: paths, disconnected: { true })
            _ = try? store.update { entries in
                if (try? Data(contentsOf: store.url)) == selection { entries.removeAll() }
            }
        }
        let st = try await status()
        await OnDemandStore.shared.syncSnapshotNow(client: self)
        return ApplyOutcome(
            status: st,
            applied: true,
            revision: revision,
            error: "",
            validation: validation,
            applyResult: st.lastApply?.result,
            updatedDocument: prepare.configDocument
        )
    }

    private func confirm(_ prepare: NEPreparePayload, restarted: Bool) async throws {
        var record = NEOperationRequest(operation: "record-apply", paths: paths)
        record.candidateDir = prepare.candidateGeneration
        record.expectedRevision = prepare.intentDigest
        record.applied = true
        record.restarted = restarted
        record.tunnelConnected = true
        let result = try await invokeCore(record)
        guard result.ok else { throw BackendClientError.processFailed(result.error ?? "本机状态同步失败") }
    }

    private func recordFailedApply(
        candidateDir: String? = nil,
        restarted: Bool = false,
        tunnelConnected: Bool = false,
        errorMessage: String,
        revision: String,
        validation: ValidationResult?
    ) async -> ApplyOutcome {
        var failReq = NEOperationRequest(operation: "record-apply", paths: paths)
        failReq.applied = false
        failReq.restarted = restarted
        failReq.tunnelConnected = tunnelConnected
        failReq.candidateDir = candidateDir
        failReq.tunnelError = errorMessage
        let recorded = try? await invokeCore(failReq)
        let st = await resolveStatus(recorded?.status, defaultError: errorMessage)
        return ApplyOutcome(
            status: st,
            applied: false,
            revision: revision,
            error: errorMessage,
            validation: validation,
            applyResult: recorded?.applyResult
        )
    }

    // MARK: - Status, Diff, Logs, Versions

    func status() async throws -> RuntimeStatus {
        let manager = try? await Self.loadTunnelManager()
        let isConnected = manager?.connection.status == .connected
        if isConnected,
           let session = manager?.connection as? NETunnelProviderSession,
           let replyData = try? await Self.sendMessage(NEOperationRequest(operation: "status", paths: paths), over: session),
           let live = try? JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: replyData),
           let liveStatus = live.status {
            return liveStatus
        }

        var req = NEOperationRequest(operation: "status", paths: paths)
        req.tunnelConnected = isConnected
        let response = try await invokeCore(req)
        guard response.ok, let st = response.status else {
            throw BackendClientError.processFailed(response.error ?? "状态获取失败")
        }
        return st
    }

    func overviewState() async throws -> OverviewLifecycleState {
        let manager = try? await Self.loadTunnelManager()
        let isConnected = manager?.connection.status == .connected
        var req = NEOperationRequest(operation: "state", paths: paths)
        req.tunnelConnected = isConnected
        var state = try await invokePayload(req, as: OverviewLifecycleState.self, fallbackError: "状态获取失败")
        if isConnected,
           let session = manager?.connection as? NETunnelProviderSession,
           let replyData = try? await Self.sendMessage(NEOperationRequest(operation: "status", paths: paths), over: session),
           let live = try? JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: replyData),
           let liveStatus = live.status {
            let reconciledPending: Bool
            if liveStatus.healthy && !liveStatus.runtimeDigest.isEmpty && !state.saved.runtimeDigest.isEmpty {
                reconciledPending = state.saved.available && state.saved.validation.ok
                    && (liveStatus.runtimeDigest != state.saved.runtimeDigest)
            } else {
                reconciledPending = state.pendingApply
            }
            state = OverviewLifecycleState(
                saved: state.saved,
                active: liveStatus,
                pendingApply: reconciledPending
            )
        }
        return Self.reconcileOverview(state, confirmedDisconnected: manager?.connection.status == .disconnected)
    }

    // The saved enable flag describes a configuration, not a live VPN session.
    // When the tunnel is confirmed disconnected, there is no active runtime to
    // drift from, so pendingApply must be false regardless of saved.enabled.
    static func reconcileOverview(_ state: OverviewLifecycleState, confirmedDisconnected: Bool) -> OverviewLifecycleState {
        guard confirmedDisconnected, !state.active.healthy,
              state.active.error.isEmpty || state.active.error == "Network Extension 隧道未连接" else { return state }
        var result = state
        result.active = RuntimeStatus()
        result.active.lastApply = state.active.lastApply
        result.pendingApply = false
        return result
    }

    func diff(document: String?) async throws -> IntentDiffPayload {
        var req = NEOperationRequest(operation: "diff", paths: paths)
        if let document, !document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.document = document
        }
        return try await invokePayload(req, as: IntentDiffPayload.self, fallbackError: "变更对比失败")
    }

    func logs() async throws -> String {
        struct LogsPayload: Decodable { let logs: String }
        if let manager = try? await Self.loadTunnelManager(),
           manager.connection.status == .connected,
           let session = manager.connection as? NETunnelProviderSession,
           let replyData = try? await Self.sendMessage(NEOperationRequest(operation: "logs", paths: paths), over: session),
           let reply = try? JSONDecoder().decode(CoreResponseEnvelope<LogsPayload>.self, from: replyData),
           let logs = reply.payload?.logs,
           !logs.isEmpty {
            return "== PacketTunnel ==\n" + logs
        }
        if Bundle.main.bundleURL.pathExtension == "app",
           let extLogs = try? await TunnelClient.readLogs(),
           !extLogs.isEmpty {
            return extLogs
        }
        let response = try await invokeCore(NEOperationRequest(operation: "logs", paths: paths), payloadType: LogsPayload.self)
        return response.payload?.logs ?? ""
    }

    func clearLogs() async throws {
        var clearError: Error?
        if let manager = try? await Self.loadTunnelManager(),
           manager.connection.status == .connected,
           let session = manager.connection as? NETunnelProviderSession {
            do {
                let replyData = try await Self.sendMessage(NEOperationRequest(operation: "clear-logs", paths: paths), over: session)
                let reply = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: replyData)
                if !reply.ok {
                    clearError = BackendClientError.processFailed(reply.error ?? "清空运行中日志失败")
                }
            } catch {
                clearError = error
            }
        } else if Bundle.main.bundleURL.pathExtension == "app" {
            do {
                try await TunnelClient.clearLogs(ignoreMissingService: true)
            } catch {
                clearError = error
            }
        }
        let localResp = try await invokeCore(NEOperationRequest(operation: "clear-logs", paths: paths))
        if !localResp.ok && clearError == nil {
            clearError = BackendClientError.processFailed(localResp.error ?? "清空本地日志失败")
        }
        if let clearError {
            throw clearError
        }
    }

    func versions() async throws -> RuntimeVersions {
        struct VersionsPayload: Decodable {
            let helper: String
            let singBox: String
            let singBoxTags: [String]
            let geoVersion: String
            let geoRuleCount: Int?

            enum CodingKeys: String, CodingKey {
                case helper
                case singBox = "sing_box"
                case singBoxTags = "sing_box_tags"
                case geoVersion = "geo_version"
                case geoRuleCount = "geo_rule_count"
            }
        }
        let decoded = try await invokePayload(
            NEOperationRequest(operation: "versions", paths: paths),
            as: VersionsPayload.self,
            fallbackError: "读取版本信息失败"
        )
        return RuntimeVersions(
            helper: decoded.helper,
            singBox: decoded.singBox,
            singBoxTags: decoded.singBoxTags,
            geoVersion: decoded.geoVersion,
            geoRuleCount: decoded.geoRuleCount
        )
    }

    // MARK: - Import / Export / Geo / Probe / Subscriptions

    func parseWireGuard(document: String) async throws -> WireGuardImportResult {
        var req = NEOperationRequest(operation: "parse-wireguard", paths: paths)
        req.document = document
        return try await invokePayload(req, as: WireGuardImportResult.self, fallbackError: "解析 WireGuard 配置失败")
    }

    func parseNodes(document: String) async throws -> NodeImportResult {
        var req = NEOperationRequest(operation: "parse-nodes", paths: paths)
        req.document = document
        return try await invokePayload(req, as: NodeImportResult.self, fallbackError: "节点导入失败")
    }

    func exportNode(node: JSONValue) async throws -> String {
        let data = try Self.prettyJSONEncoder.encode(node)
        var req = NEOperationRequest(operation: "export-node", paths: paths)
        req.document = String(decoding: data, as: UTF8.self)
        struct ExportPayload: Decodable { let uri: String }
        let decoded = try await invokePayload(req, as: ExportPayload.self, fallbackError: "导出节点失败")
        guard !decoded.uri.isEmpty else {
            throw BackendClientError.processFailed("导出节点失败")
        }
        return decoded.uri
    }

    func probe(kind: String, nodeID: String?, routeID: String?, download: Bool) async throws -> ProbeLatestResult {
        var req = NEOperationRequest(operation: "probe", paths: paths)
        req.kind = kind
        req.nodeID = nodeID
        req.routeID = routeID
        req.download = download
        return try await invokePayload(req, as: ProbeLatestResult.self, fallbackError: "网络测速失败")
    }

    func diagnostics() async throws -> ProbeDiagnostics {
        try await invokePayload(
            NEOperationRequest(operation: "diagnostics", paths: paths),
            as: ProbeDiagnostics.self,
            fallbackError: "诊断读取失败"
        )
    }

    func probeResults() async throws -> ProbeLatestResults {
        try await invokePayload(
            NEOperationRequest(operation: "probe-results", paths: paths),
            as: ProbeLatestResults.self,
            fallbackError: "测速结果读取失败"
        )
    }

    func subscriptionStatuses() async throws -> [SubscriptionRuntimeStatus] {
        struct Payload: Decodable {
            let subscriptions: [SubscriptionRuntimeStatus]
        }
        let response = try await invokeCore(
            NEOperationRequest(operation: "subscription-status", paths: paths),
            payloadType: Payload.self
        )
        guard response.ok, let payload = response.payload else {
            throw Self.mapSubscriptionError(response, fallback: "读取订阅状态失败。")
        }
        return payload.subscriptions
    }

    func updateSubscription(id: String) async throws {
        try await refreshSubscription(id: id)
    }

    func updateDueSubscriptions() async throws {
        guard let manager = try await Self.loadTunnelManager(), manager.connection.status == .connected,
              try await invokePayload(NEOperationRequest(operation: "subscription-due", paths: paths),
                                      as: Bool.self, fallbackError: "无法检查订阅") else { return }
        try await refreshSubscription(id: nil)
    }

    func sourceRefreshRequest(id: String?) async throws -> NEOperationRequest {
        let address: String?
        if let id {
            address = try await subscriptionStatuses().first { $0.id == id }?.url
        } else {
            address = nil
        }
        let local = address.flatMap { LocalSourceFile.isLocal($0) ? $0 : nil }
        var req = NEOperationRequest(operation: local == nil ? "subscription-update" : "subscription-file", paths: paths)
        req.id = id
        if let local {
            req.target = local
            req.document = try await Task.detached(priority: .userInitiated) {
                try LocalSourceFile.read(local)
            }.value
        }
        return req
    }

    private func refreshSubscription(id: String?) async throws {
        let req = try await sourceRefreshRequest(id: id)
        let response: CoreResponseEnvelope<EmptyPayload>
        if let session = try await Self.loadTunnelManager()?.connection as? NETunnelProviderSession,
           session.status != .disconnected && session.status != .invalid {
            guard session.status == .connected else {
                throw BackendClientError.processFailed("Steer 正在切换连接，请稍后重试")
            }
            let before = try await overviewState()
            if req.operation == "subscription-file" {
                // Parse in the app, then stage only the validated state for reload.
                response = try await invokeCore(req)
            } else {
                let data = try await TunnelClient.refresh(paths, subscription: id)
                response = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: data)
            }
            if response.ok, (before.saved.enabled || session.status == .connected), before.saved.validation.ok, !before.pendingApply,
               session.status == .connected {
                var prepReq = NEOperationRequest(operation: "prepare-refreshed", paths: paths)
                prepReq.tunnelConnected = true
                let refreshed = try await invokeCore(prepReq)
                guard refreshed.ok else { throw BackendClientError.processFailed(refreshed.error ?? "同步后配置无效") }
                if let prepare = refreshed.prepare, session.status == .connected {
                    _ = try await Self.ensureTunnelManager(capturePrivate: prepare.networkSettings?.capturePrivateRules == true)
                    var reload = NEOperationRequest(operation: "reload", paths: paths)
                    reload.id = try await TunnelClient.stage(paths, digest: prepare.intentDigest).token
                    reload.unchanged = prepare.unchanged
                    let result = try await Self.sendMessage(reload, over: session)
                    let reply = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: result)
                    guard reply.ok && reply.applied == true else {
                        throw BackendClientError.processFailed(reply.error ?? "订阅已保存，应用失败")
                    }
                    try await confirm(prepare, restarted: !prepare.unchanged)
                }
            }
        } else {
            guard id != nil else { return }
            response = try await invokeCore(req)
        }
        guard response.ok else {
            throw Self.mapSubscriptionError(response, fallback: "订阅更新失败。")
        }
        await OnDemandStore.shared.syncSnapshotNow(client: self)
    }

    func cleanSubscription(id: String, nodeID: String) async throws {
        var req = NEOperationRequest(operation: "subscription-clean", paths: paths)
        req.id = id
        req.nodeID = nodeID
        let response = try await invokeCore(req)
        guard response.ok else {
            throw Self.mapSubscriptionError(response, fallback: "失效节点清理失败。")
        }
        await OnDemandStore.shared.syncSnapshotNow(client: self)
    }

    func subscriptionNodes() async throws -> SubscriptionNodeInventory {
        let response = try await invokeCore(
            NEOperationRequest(operation: "subscription-nodes", paths: paths),
            payloadType: SubscriptionNodeInventory.self
        )
        guard response.ok, let payload = response.payload else {
            throw Self.mapSubscriptionError(response, fallback: "订阅节点读取失败。")
        }
        return payload
    }

    func setSubscriptionNodeEnabled(
        subscriptionID: String,
        nodeID: String,
        enabled: Bool
    ) async throws -> SubscriptionNodeInventory {
        var req = NEOperationRequest(operation: "subscription-node-set", paths: paths)
        req.id = subscriptionID
        req.nodeID = nodeID
        req.enabled = enabled
        let response = try await invokeCore(req, payloadType: SubscriptionNodeInventory.self)
        guard response.ok, let payload = response.payload else {
            throw Self.mapSubscriptionError(response, fallback: "订阅节点状态未更新。")
        }
        await OnDemandStore.shared.syncSnapshotNow(client: self)
        return payload
    }

    func geoCatalog(kind: String) async throws -> [String] {
        let manifestPath = (paths.geoDataDirectory as NSString).appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestPath) else {
            return []
        }
        var req = NEOperationRequest(operation: "geo-catalog", paths: paths)
        req.kind = kind
        struct CatalogPayload: Decodable { let names: [String] }
        return try await invokePayload(req, as: CatalogPayload.self, fallbackError: "读取 Geo 分类失败").names
    }

    func databaseStatus(_ kind: DatabaseKind) async throws -> DatabaseInfo {
        var request = NEOperationRequest(operation: "database-status", paths: paths)
        request.kind = kind.rawValue
        return try await invokePayload(request, fallbackError: "无法读取本机数据版本")
    }

    func updateDatabase(_ kind: DatabaseKind) async throws -> DatabaseInfo {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 240
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = try kind.source()
        let (download, response) = try await session.download(from: source)
        defer { try? FileManager.default.removeItem(at: download) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == source.host else {
            throw BackendClientError.processFailed("无法下载\(kind.title)，请检查网络后重试。")
        }
        var request = NEOperationRequest(operation: "database-install", paths: paths)
        request.kind = kind.rawValue
        request.downloadPath = download.path
        let info: DatabaseInfo = try await invokePayload(request, fallbackError: "无法更新本机数据")
        if kind == .geo {
            await OnDemandStore.shared.syncSnapshotNow(client: self)
        }
        return info
    }

    func resolveNodeAddresses(_ host: String) async throws -> [String] {
        var request = NEOperationRequest(operation: "node-resolve", paths: paths)
        request.target = host
        let answer: DomainAnswer = try await invokePayload(request, fallbackError: "节点域名解析失败")
        return answer.addresses
    }

    func ipRegions(_ addresses: [String]) async throws -> IPRegionResult {
        var request = NEOperationRequest(operation: "ip-regions", paths: paths)
        request.addresses = addresses
        return try await invokePayload(request, as: IPRegionResult.self, fallbackError: "读取 IP 地区失败")
    }

    // MARK: - Live Telemetry via NE Provider Session

    func diagnose(_ input: DomainInput, document: String?) async throws -> DomainReport {
        guard let port = input.portNumber, input.validHost else {
            throw BackendClientError.processFailed("请输入完整域名或 IP 地址，以及 1–65535 的端口")
        }
        let live = document == nil
        var request = NEOperationRequest(operation: live ? "domain-live" : "domain-preview", paths: paths)
        request.target = input.host
        request.kind = input.network
        request.port = port
        var report: DomainReport
        if live {
            let session = try await Self.requireConnectedSession()
            let data = try await Self.sendMessage(request, over: session, timeout: 10)
            let response = try JSONDecoder().decode(CoreResponseEnvelope<DomainReport>.self, from: data)
            guard response.ok, let value = response.payload, value.loaded else {
                throw BackendClientError.processFailed(response.error ?? "无法读取本次连接，请稍后重试")
            }
            report = value
            // Only an explicit comparison can send this hostname to the Mac's resolver.
            if input.querySystem && !input.isIP {
                try Task.checkCancellation()
                var comparison = NEOperationRequest(operation: "domain-system", paths: paths)
                comparison.target = report.host
                let system = try await invokePayload(comparison, as: DomainAnswer.self, fallbackError: "系统查询失败")
                report.answers = (report.answers ?? []) + [system]
            }
        } else {
            request.document = document
            request.querySystem = input.querySystem && !input.isIP
            report = try await invokePayload(request, as: DomainReport.self, fallbackError: "无法推演，请检查工作副本")
        }
        let dnsValid = input.isIP ? report.dns.isEmpty : report.dns.count == 2
        guard report.loaded == live, dnsValid, !report.routes.isEmpty else {
            throw BackendClientError.invalidResponse
        }
        return report
    }

    func inspectConfiguration(document: String, loaded: Bool) async throws -> ConfigurationInspection {
        let reply: CoreResponseEnvelope<ConfigurationInspection>
        if loaded {
            // No local fallback and no draft sent to the running tunnel.
            let session = try await Self.requireConnectedSession()
            let request = NEOperationRequest(operation: "loaded-configuration", paths: paths)
            let data = try await Self.sendMessage(request, over: session)
            reply = try JSONDecoder().decode(CoreResponseEnvelope<ConfigurationInspection>.self, from: data)
        } else {
            var request = NEOperationRequest(operation: "preview-configuration", paths: paths)
            request.document = document
            reply = try await invokeCore(request, payloadType: ConfigurationInspection.self)
        }
        guard reply.ok, let view = reply.payload, view.loaded == loaded, !view.configuration.isEmpty else {
            throw BackendClientError.processFailed("无法读取配置")
        }
        return view
    }

    static func fetchTelemetry() async throws -> TelemetrySnapshot {
        guard let manager = try await loadTunnelManager(),
              manager.connection.status == .connected,
              let session = manager.connection as? NETunnelProviderSession else {
            return TelemetrySnapshot(available: false)
        }
        let req = NEOperationRequest(operation: "telemetry", paths: .shared)
        let data = try await sendMessage(req, over: session)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: data)
        guard response.ok, let telemetry = response.telemetry else {
            throw BackendClientError.processFailed(response.error ?? "遥测数据获取失败")
        }
        return telemetry
    }

    static func closeTelemetryConnection(id: String?) async throws {
        let session = try await requireConnectedSession()
        var req = NEOperationRequest(operation: "close-connection", paths: .shared)
        if let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            req.connectionID = clean
        }
        let data = try await sendMessage(req, over: session)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: data)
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
        let session = try await requireConnectedSession()
        var req = NEOperationRequest(operation: "select-proxy", paths: .shared)
        req.group = cleanGroup
        req.target = cleanTarget
        let data = try await sendMessage(req, over: session)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: data)
        guard response.ok else {
            throw BackendClientError.processFailed(response.error ?? "切换出口节点失败")
        }
    }

    static func testTunnel(_ probe: TunnelProbe) async throws -> String {
        struct Result: Decodable {
            let milliseconds: Int?
            let bytes_per_second: Int64?
        }
        var request = NEOperationRequest(operation: "wireguard-probe", paths: .shared)
        request.id = probe.tunnelID
        request.routeID = probe.routeID
        request.download = probe.download
        request.target = probe.target
        let session = try await requireConnectedSession()
        let data = try await sendMessage(request, over: session, timeout: probe.download ? 24 : 12)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<Result>.self, from: data)
        guard response.ok, let metric = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "隧道测速失败")
        }
        if probe.download, let speed = metric.bytes_per_second, speed > 0 {
            return String(format: "%.1f Mbps", Double(speed) * 8 / 1_000_000)
        }
        if !probe.download, let ms = metric.milliseconds, ms > 0 { return "\(ms) ms" }
        throw BackendClientError.invalidResponse
    }

    static func testSelectorAuto(config: JSONValue, members: [String]) async throws -> SmartSwitchProbeOutput {
        let payload = JSONValue.object([
            "config": config,
            "members": .array(members.map(JSONValue.string)),
        ])
        let encoded = try JSONEncoder().encode(payload)
        guard let document = String(data: encoded, encoding: .utf8) else {
            throw BackendClientError.invalidResponse
        }
        var req = NEOperationRequest(operation: "smart-switch-probe", paths: .shared)
        req.document = document
        let data: Data
        if let manager = try? await loadTunnelManager() {
            switch manager.connection.status {
            case .connected:
                guard let session = manager.connection as? NETunnelProviderSession else {
                    throw BackendClientError.processFailed("无法访问正在运行的系统隧道会话")
                }
                data = try await sendMessage(req, over: session, timeout: 14)
            case .disconnected, .invalid:
                data = try await SteerNECoreBridge.invokeAsync(req)
            case .connecting, .reasserting, .disconnecting:
                throw BackendClientError.processFailed("VPN 正在连接或切换中，请等待稳定后再测试探针")
            @unknown default:
                data = try await SteerNECoreBridge.invokeAsync(req)
            }
        } else {
            data = try await SteerNECoreBridge.invokeAsync(req)
        }
        let response = try JSONDecoder().decode(CoreResponseEnvelope<SmartSwitchProbeOutput>.self, from: data)
        guard response.ok, let result = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "智能切换探针测试失败")
        }
        return result
    }

    static func triggerSelectorAuto(routeID: String?) async throws {
        let session = try await requireConnectedSession()
        var req = NEOperationRequest(operation: "smart-switch-trigger", paths: .shared)
        if let clean = routeID?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            req.routeID = clean
        }
        let data = try await sendMessage(req, over: session, timeout: 10)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: data)
        guard response.ok else {
            throw BackendClientError.processFailed(response.error ?? "触发智能切换探测失败")
        }
    }

    static func testTelemetryDelay(group: String?, target: String?) async throws -> [String: Int] {
        var req = NEOperationRequest(operation: "delay-test", paths: .shared)
        if let g = group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            req.group = g
        } else if let t = target?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            req.target = t
        } else {
            throw BackendClientError.processFailed("测速目标不能为空")
        }
        struct DelayPayload: Decodable { let delays: [String: Int]? }
        let session = try await requireConnectedSession()
        let data = try await sendMessage(req, over: session)
        let response = try JSONDecoder().decode(CoreResponseEnvelope<DelayPayload>.self, from: data)
        guard response.ok, let payload = response.payload else {
            throw BackendClientError.processFailed(response.error ?? "实时延迟测试失败")
        }
        return payload.delays ?? [:]
    }

    // MARK: - Helpers

    private func resolveStatus(_ existing: RuntimeStatus?, defaultError: String) async -> RuntimeStatus {
        if let existing {
            return existing
        }
        return await fallbackStatus(defaultError: defaultError)
    }

    private func fallbackStatus(defaultError: String) async -> RuntimeStatus {
        if let fetched = try? await status() {
            return fetched
        }
        var fallback = RuntimeStatus()
        fallback.error = defaultError
        return fallback
    }

    private func invokeCore<Payload: Decodable>(
        _ request: NEOperationRequest,
        payloadType: Payload.Type = EmptyPayload.self
    ) async throws -> CoreResponseEnvelope<Payload> {
        let data = try await SteerNECoreBridge.invokeAsync(request)
        return try JSONDecoder().decode(CoreResponseEnvelope<Payload>.self, from: data)
    }

    private func invokePayload<Payload: Decodable>(
        _ request: NEOperationRequest,
        as type: Payload.Type = Payload.self,
        fallbackError: String
    ) async throws -> Payload {
        let response = try await invokeCore(request, payloadType: type)
        guard response.ok, let payload = response.payload else {
            throw BackendClientError.processFailed(response.error ?? fallbackError)
        }
        return payload
    }

    private static func mapSubscriptionError<Payload: Decodable>(
        _ response: CoreResponseEnvelope<Payload>,
        fallback: String
    ) -> BackendClientError {
        if let code = response.errorCode, !code.isEmpty {
            return .subscriptionOperationFailed(
                code: code,
                detail: response.error ?? fallback,
                validation: response.validation
            )
        }
        return .processFailed(response.error ?? fallback)
    }

    private func hasLegacyLaunchDaemonArtifacts() async -> Bool {
        struct LegacyPayload: Decodable { let present: Bool }
        guard !paths.legacySupportDirectory.isEmpty else {
            return false
        }
        let req = NEOperationRequest(operation: "has-legacy-launchdaemon", paths: paths)
        return (try? await invokePayload(req, as: LegacyPayload.self, fallbackError: ""))?.present ?? false
    }

    private static func cleanupLegacyLaunchDaemons(removeUserData: Bool) async throws {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("uninstall-embedded-payload.sh"),
            Bundle.main.resourceURL?.appendingPathComponent("payload/uninstall-embedded-payload.sh"),
        ].compactMap { $0 }
        guard let uninstaller = candidates.first(where: { fm.isReadableFile(atPath: $0.path) }) else {
            throw BackendClientError.processFailed("当前运行包未附带内嵌卸载脚本 uninstall-embedded-payload.sh")
        }
        let escaped = uninstaller.path.replacingOccurrences(of: "'", with: "'\\''")
        let arg = removeUserData ? " --remove-user-data" : ""
        try await runPrivilegedShell("/bin/sh '\(escaped)'\(arg)")
    }

    private static func runPrivilegedShell(_ command: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let escaped = command
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScriptSource = "do shell script \"\(escaped)\" with administrator privileges"
            var errorDict: NSDictionary?
            guard let script = NSAppleScript(source: appleScriptSource) else {
                throw BackendClientError.processFailed("无法构造管理员授权脚本")
            }
            _ = script.executeAndReturnError(&errorDict)
            if let errorDict {
                if let num = errorDict[NSAppleScript.errorNumber] as? Int, num == -128 {
                    throw BackendClientError.processFailed("已取消管理员授权")
                }
                let msg = (errorDict[NSAppleScript.errorMessage] as? String) ?? "管理员脚本执行失败"
                throw BackendClientError.processFailed(msg)
            }
        }.value
    }

    // MARK: - On-Demand Automation

    private static func applyContinuitySafeguards(to proto: NETunnelProviderProtocol) {
        // Keep Apple Continuity / AirDrop / iPhone Mirroring / Universal Clipboard /
        // Screen Sharing / APNs traffic excluded from VPN interception.
        proto.includeAllNetworks = false
        if #available(macOS 13.3, *) {
            proto.excludeAPNs = true
        }
        if #available(macOS 14.4, *) {
            proto.excludeDeviceCommunication = true
        }
    }

    private static func continuitySafeguardsMatch(_ proto: NETunnelProviderProtocol) -> Bool {
        guard !proto.includeAllNetworks else { return false }
        if #available(macOS 13.3, *), !proto.excludeAPNs { return false }
        if #available(macOS 14.4, *), !proto.excludeDeviceCommunication { return false }
        return true
    }

    private static func pauseManagerOnDemand(_ manager: NETunnelProviderManager, forAppQuit: Bool) async throws {
        if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            var cfg = proto.providerConfiguration ?? [:]
            cfg[SteerConstants.onDemandArmedKey] = false
            proto.providerConfiguration = cfg
            manager.protocolConfiguration = proto
        }
        manager.isOnDemandEnabled = false
        try await manager.saveToPreferences()
        try? await manager.loadFromPreferences()
        Self.tunnelManagerCache.update(manager)
        try? await TunnelClient.disarmOnDemand(ignoreMissingService: true)
        await MainActor.run {
            if forAppQuit {
                OnDemandStore.shared.markPausedByAppQuit()
            } else {
                OnDemandStore.shared.markPausedByManualDisconnect()
            }
        }
    }

    func readOnDemandSystemStatus() async -> OnDemandSystemStatus {
        guard let manager = try? await Self.loadTunnelManager(forceReload: true) else {
            return OnDemandSystemStatus()
        }
        let proto = manager.protocolConfiguration as? NETunnelProviderProtocol
        let armed = (proto?.providerConfiguration?[SteerConstants.onDemandArmedKey] as? Bool) ?? false
        return OnDemandSystemStatus(
            hasProfile: true,
            isOnDemandEnabled: manager.isOnDemandEnabled && armed,
            ruleCount: manager.onDemandRules?.count ?? 0,
            disconnectOnSleep: proto?.disconnectOnSleep ?? false
        )
    }

    func applyOnDemand(_ settings: OnDemandSettings) async throws {
        try paths.prepareContainerAndSeedGeoData()
        let neRules = settings.enabled ? try settings.buildNERules() : []

        var preparedDigest: String?
        var capturePrivate: Bool?
        if settings.enabled {
            let prepResp = try await invokeCore(NEOperationRequest(operation: "prepare-ondemand", paths: paths))
            if let validation = prepResp.validation, !validation.ok {
                throw BackendClientError.validationFailed(validation)
            }
            guard prepResp.ok, let prepare = prepResp.prepare,
                  let digest = prepare.intentDigest, !digest.isEmpty else {
                throw BackendClientError.processFailed(prepResp.error ?? "准备自动启停配置失败")
            }
            preparedDigest = digest
            capturePrivate = prepare.networkSettings?.capturePrivateRules == true
        }

        let manager = try await Self.ensureTunnelManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        var providerConfig = proto.providerConfiguration ?? [:]

        if settings.enabled, let digest = preparedDigest {
            try await TunnelClient.syncOnDemand(paths, digest: digest)
            providerConfig[SteerConstants.onDemandOwnerUIDKey] = NSNumber(value: getuid())
            providerConfig[SteerConstants.onDemandArmedKey] = true
            if let capturePrivate,
               manager.connection.status == .disconnected || manager.connection.status == .invalid {
                proto.excludeLocalNetworks = !capturePrivate
                proto.enforceRoutes = capturePrivate
            }
            Self.applyContinuitySafeguards(to: proto)
            proto.providerConfiguration = providerConfig
            proto.disconnectOnSleep = settings.disconnectOnSleep
            manager.protocolConfiguration = proto
            manager.onDemandRules = neRules
            manager.isOnDemandEnabled = true
        } else {
            providerConfig.removeValue(forKey: SteerConstants.onDemandOwnerUIDKey)
            providerConfig.removeValue(forKey: SteerConstants.onDemandArmedKey)
            Self.applyContinuitySafeguards(to: proto)
            proto.providerConfiguration = providerConfig.isEmpty ? nil : providerConfig
            proto.disconnectOnSleep = settings.disconnectOnSleep
            manager.protocolConfiguration = proto
            manager.isOnDemandEnabled = false
            manager.onDemandRules = nil
        }

        manager.localizedDescription = SteerConstants.vpnLocalizedDescription
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        Self.tunnelManagerCache.update(manager)
        if !settings.enabled {
            try await TunnelClient.clearOnDemand(ignoreMissingService: true)
        }
    }

    func refreshOnDemandSnapshotIfActive(settings: OnDemandSettings) async throws {
        guard settings.enabled else { return }
        guard let manager = try await Self.loadTunnelManager(forceReload: true),
              manager.isOnDemandEnabled else { return }
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        guard (proto.providerConfiguration?[SteerConstants.onDemandArmedKey] as? Bool) == true else { return }
        let prepResp = try await invokeCore(NEOperationRequest(operation: "prepare-ondemand", paths: paths))
        guard prepResp.ok, let prepare = prepResp.prepare,
              let digest = prepare.intentDigest, !digest.isEmpty else { return }
        try await TunnelClient.syncOnDemand(paths, digest: digest)
        let existingUID = (proto.providerConfiguration?[SteerConstants.onDemandOwnerUIDKey] as? NSNumber)?.uint32Value
        let capturePrivate = prepare.networkSettings?.capturePrivateRules == true
        let disconnected = manager.connection.status == .disconnected || manager.connection.status == .invalid
        let routeNeedsUpdate = disconnected && (proto.excludeLocalNetworks != !capturePrivate || proto.enforceRoutes != capturePrivate)
        if existingUID != getuid() || routeNeedsUpdate || !Self.continuitySafeguardsMatch(proto) {
            var providerConfig = proto.providerConfiguration ?? [:]
            providerConfig[SteerConstants.onDemandOwnerUIDKey] = NSNumber(value: getuid())
            providerConfig[SteerConstants.onDemandArmedKey] = true
            proto.providerConfiguration = providerConfig
            Self.applyContinuitySafeguards(to: proto)
            if routeNeedsUpdate {
                proto.excludeLocalNetworks = !capturePrivate
                proto.enforceRoutes = capturePrivate
            }
            manager.protocolConfiguration = proto
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            Self.tunnelManagerCache.update(manager)
        }
    }

    private final class TunnelManagerCache: @unchecked Sendable {
        private let lock = NSLock()
        private var hasLoaded = false
        private var manager: NETunnelProviderManager?
        private var lastObservedStatus: NEVPNStatus?
        private var inflightLoad: Task<NETunnelProviderManager?, Error>?

        func load(forceReload: Bool) async throws -> NETunnelProviderManager? {
            let task: Task<NETunnelProviderManager?, Error> = lock.withLock {
                if !forceReload, hasLoaded {
                    let cached = manager
                    return Task { cached }
                }
                if !forceReload, let existingTask = inflightLoad {
                    return existingTask
                }
                let newTask = Task<NETunnelProviderManager?, Error> {
                    let managers = try await NETunnelProviderManager.loadAllFromPreferences()
                    let matched = managers.first { item in
                        guard let proto = item.protocolConfiguration as? NETunnelProviderProtocol else {
                            return false
                        }
                        return proto.providerBundleIdentifier == SteerConstants.tunnelBundleIdentifier
                    }
                    self.update(matched)
                    return matched
                }
                inflightLoad = newTask
                return newTask
            }
            do {
                let resolved = try await task.value
                lock.withLock {
                    if inflightLoad == task {
                        inflightLoad = nil
                    }
                }
                return resolved
            } catch {
                lock.withLock {
                    if inflightLoad == task {
                        inflightLoad = nil
                    }
                }
                throw error
            }
        }

        func update(_ next: NETunnelProviderManager?) {
            lock.withLock {
                hasLoaded = true
                manager = next
                lastObservedStatus = next?.connection.status
            }
        }

        var confirmedDisconnected: Bool {
            lock.withLock { manager?.connection.status == .disconnected }
        }

        func consumeStatusChange(from notification: Notification) -> NEVPNStatus? {
            guard let connection = notification.object as? NEVPNConnection else {
                return nil
            }
            return lock.withLock {
                guard let manager, manager.connection === connection else {
                    return nil
                }
                let status = connection.status
                guard status != lastObservedStatus else {
                    return nil
                }
                lastObservedStatus = status
                return status
            }
        }
    }

    private static let tunnelManagerCache = TunnelManagerCache()

    static var confirmedDisconnected: Bool { tunnelManagerCache.confirmedDisconnected }

    static func consumeSteerVPNStatusChange(_ notification: Notification) -> NEVPNStatus? {
        tunnelManagerCache.consumeStatusChange(from: notification)
    }

    static func invalidateCachedTunnelManager() {
        _ = Task { try? await tunnelManagerCache.load(forceReload: true) }
    }

    private static func loadTunnelManager(forceReload: Bool = false) async throws -> NETunnelProviderManager? {
        try await tunnelManagerCache.load(forceReload: forceReload)
    }

    private static func ensureTunnelManager(capturePrivate: Bool? = nil) async throws -> NETunnelProviderManager {
        let existing = try await loadTunnelManager(forceReload: true)
        if existing == nil || existing?.connection.status == .disconnected || existing?.connection.status == .invalid {
            try await TunnelActivation.activate()
        }
        let manager = existing ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()

        // Changing the VPN routing flags on an active session is not a hot
        // reload. Keep the running session intact and surface the required restart.
        let capture = capturePrivate ?? (existing != nil && proto.enforceRoutes && !proto.excludeLocalNetworks)
        let routeFlagsMatch = proto.excludeLocalNetworks == !capture && proto.enforceRoutes == capture
        if !routeFlagsMatch, existing != nil, manager.connection.status != .disconnected,
           manager.connection.status != .invalid {
            throw BackendClientError.processFailed("私网接管范围已改变。请断开 Steer 后重新连接以应用新路由。")
        }
        let alreadyConfigured = existing != nil
            && manager.isEnabled
            && manager.localizedDescription == SteerConstants.vpnLocalizedDescription
            && proto.providerBundleIdentifier == SteerConstants.tunnelBundleIdentifier
            && proto.serverAddress == SteerConstants.vpnServerAddress
            && continuitySafeguardsMatch(proto)
            && routeFlagsMatch
        if alreadyConfigured {
            tunnelManagerCache.update(manager)
            return manager
        }

        proto.providerBundleIdentifier = SteerConstants.tunnelBundleIdentifier
        proto.serverAddress = SteerConstants.vpnServerAddress
        // For explicit private destinations the NE included/excluded routes
        // control LAN access, including directly attached subnets.
        applyContinuitySafeguards(to: proto)
        proto.excludeLocalNetworks = !capture
        proto.enforceRoutes = capture
        manager.protocolConfiguration = proto
        manager.localizedDescription = SteerConstants.vpnLocalizedDescription
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        tunnelManagerCache.update(manager)
        return manager
    }

    private static func requireConnectedSession() async throws -> NETunnelProviderSession {
        guard let manager = try await loadTunnelManager(),
              manager.connection.status == .connected,
              let session = manager.connection as? NETunnelProviderSession else {
            throw BackendClientError.processFailed("Steer Network Extension 隧道未连接")
        }
        return session
    }

    private static func sendMessage(
        _ request: NEOperationRequest,
        over session: NETunnelProviderSession,
        timeout: TimeInterval = 12.0
    ) async throws -> Data {
        let payload = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var finished = false
            let finish: (Result<Data, Error>) -> Void = { result in
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(with: result)
                }
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(BackendClientError.processFailed("等待 Packet Tunnel 响应超时")))
            }

            do {
                try session.sendProviderMessage(payload) { reply in
                    guard let reply else {
                        finish(.failure(BackendClientError.processFailed("Packet Tunnel 未返回响应")))
                        return
                    }
                    finish(.success(reply))
                }
            } catch {
                finish(.failure(error))
            }
        }
    }

    private static let prettyJSONEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    @discardableResult
    private static func waitForVPNStatus(
        manager: NETunnelProviderManager,
        target: NEVPNStatus,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var sawConnecting = false
        while Date() < deadline {
            let current = manager.connection.status
            if current == target {
                return true
            }
            if current == .connecting || current == .reasserting {
                sawConnecting = true
            } else if target == .connected && sawConnecting && (current == .disconnected || current == .invalid) {
                return false
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return manager.connection.status == target
    }

    private static func lastDisconnectMessage(for manager: NETunnelProviderManager) async -> String? {
        await withCheckedContinuation { continuation in
            manager.connection.fetchLastDisconnectError { error in
                continuation.resume(returning: error?.localizedDescription)
            }
        }
    }

    private static func describeVPNStatus(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: return "无效配置"
        case .disconnected: return "未连接"
        case .connecting: return "正在连接…"
        case .connected: return "已连接"
        case .reasserting: return "正在重连…"
        case .disconnecting: return "正在断开…"
        @unknown default: return "未知状态"
        }
    }
}
