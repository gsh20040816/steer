// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import NetworkExtension
#if canImport(SteerShared)
import SteerShared
#endif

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

        let plugInURL = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent("SteerTunnel.appex", isDirectory: true)
        if let plugInURL, fm.fileExists(atPath: plugInURL.path) {
            facts.append(SystemComponentFact(
                id: "ne_extension",
                label: "Packet Tunnel 扩展包",
                path: plugInURL.path,
                state: .ready,
                detail: "已内嵌",
                requiredForInstallation: true
            ))
        } else {
            facts.append(SystemComponentFact(
                id: "ne_extension",
                label: "Packet Tunnel 扩展包",
                path: plugInURL?.path ?? "Contents/PlugIns/SteerTunnel.appex",
                state: .ready,
                detail: "内嵌核心就绪（开发模式）",
                requiredForInstallation: true
            ))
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

        let targetManifest = URL(fileURLWithPath: paths.geoDataDirectory).appendingPathComponent("manifest.json")
        let bundledManifest = Bundle.main.resourceURL?.appendingPathComponent("geodata-seed/manifest.json")
        let hasBundledGeo = bundledManifest.map { fm.fileExists(atPath: $0.path) } ?? false
        if fm.fileExists(atPath: targetManifest.path) {
            var geoState: SystemComponentFact.State = .ready
            var geoDetail = "就绪"
            if let bundledManifest,
               let bundledData = try? Data(contentsOf: bundledManifest),
               let installedData = try? Data(contentsOf: targetManifest),
               bundledData != installedData {
                geoState = .outdated
                geoDetail = "与 App 内置规则包版本不一致"
            }
            facts.append(SystemComponentFact(
                id: "geo_seed",
                label: "Geo 规则数据清单",
                path: targetManifest.path,
                state: geoState,
                detail: geoDetail,
                requiredForInstallation: false
            ))
        } else {
            facts.append(SystemComponentFact(
                id: "geo_seed",
                label: "Geo 规则数据清单",
                path: targetManifest.path,
                state: .inactive,
                detail: hasBundledGeo ? "首次加载自动同步" : "未附带内置 Geo 种子",
                requiredForInstallation: false
            ))
        }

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

        let manager = try? await Self.loadTunnelManager()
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
                state: manager.connection.status == .connected ? .ready : .inactive,
                detail: Self.describeVPNStatus(manager.connection.status),
                requiredForInstallation: false
            ))
        } else {
            facts.append(SystemComponentFact(
                id: "vpn_profile",
                label: "系统 Network Extension 配置",
                path: SteerConstants.tunnelBundleIdentifier,
                state: .inactive,
                detail: "首次启用时自动添加到系统 VPN 设置",
                requiredForInstallation: false
            ))
        }

        let hasArtifacts = (manager != nil) || hasLegacyArtifacts
        return SystemComponentsStatus(
            facts: facts,
            embeddedInstallerAvailable: true,
            embeddedUninstallerAvailable: true,
            hasInstalledArtifacts: hasArtifacts
        )
    }

    func installSystemComponents() async throws {
        try paths.prepareContainerAndSeedGeoData()
        // Import legacy configuration/state into the App Group before removing any legacy LaunchDaemon.
        _ = try await loadConfiguration()
        if await hasLegacyLaunchDaemonArtifacts() {
            try await Self.cleanupLegacyLaunchDaemons(removeUserData: false)
        }
        _ = try await Self.ensureTunnelManager()
    }

    func uninstallSystemComponents(removeUserData: Bool) async throws {
        if let manager = try await Self.loadTunnelManager() {
            if manager.connection.status != .disconnected && manager.connection.status != .invalid {
                manager.connection.stopVPNTunnel()
                let stopped = await Self.waitForVPNStatus(manager: manager, target: .disconnected, timeout: 8.0)
                if !stopped && manager.connection.status != .disconnected && manager.connection.status != .invalid {
                    throw BackendClientError.processFailed("等待 Network Extension 隧道停止超时，已取消卸载")
                }
            }
            try await manager.removeFromPreferences()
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
        return SaveOutcome(revision: rev, validation: validation)
    }

    func apply(document: String, expectedRevision: String) async throws -> ApplyOutcome {
        try paths.prepareContainerAndSeedGeoData()
        var req = NEOperationRequest(operation: "prepare-apply", paths: paths)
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
                if let manager = try await Self.loadTunnelManager() {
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
            manager = try await Self.ensureTunnelManager()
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
                reloadReq.candidateDir = prepare.candidateGeneration
                reloadReq.unchanged = prepare.unchanged
                let replyData = try await Self.sendMessage(reloadReq, over: session)
                let reply = try JSONDecoder().decode(CoreResponseEnvelope<EmptyPayload>.self, from: replyData)
                let st = await resolveStatus(reply.status, defaultError: reply.error ?? "")
                return ApplyOutcome(
                    status: st,
                    applied: reply.ok && (reply.applied ?? false),
                    revision: revision,
                    error: reply.error ?? "",
                    validation: validation,
                    applyResult: reply.applyResult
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
                        applyResult: nil
                    )
                }
            }
        }

        var startOptions: [String: NSObject]?
        if let cand = prepare.candidateGeneration, !cand.isEmpty {
            startOptions = [SteerConstants.candidateOptionKey: cand as NSString]
        }

        do {
            try manager.connection.startVPNTunnel(options: startOptions)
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

        // TunnelManager.Start inside SteerTunnel.appex already promoted current.json,
        // pruned old generations, and wrote last-apply.json.
        let st = try await status()
        return ApplyOutcome(
            status: st,
            applied: true,
            revision: revision,
            error: "",
            validation: validation,
            applyResult: st.lastApply?.result
        )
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
            state = OverviewLifecycleState(
                saved: state.saved,
                active: liveStatus,
                pendingApply: state.pendingApply
            )
        }
        return state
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
        let response = try await invokeCore(NEOperationRequest(operation: "logs", paths: paths), payloadType: LogsPayload.self)
        return response.payload?.logs ?? ""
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
        var req = NEOperationRequest(operation: "subscription-update", paths: paths)
        req.id = id
        let response = try await invokeCore(req)
        guard response.ok else {
            throw Self.mapSubscriptionError(response, fallback: "订阅更新失败。")
        }
    }

    func cleanSubscription(id: String, nodeID: String) async throws {
        var req = NEOperationRequest(operation: "subscription-clean", paths: paths)
        req.id = id
        req.nodeID = nodeID
        let response = try await invokeCore(req)
        guard response.ok else {
            throw Self.mapSubscriptionError(response, fallback: "失效节点清理失败。")
        }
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

    // MARK: - Live Telemetry via NE Provider Session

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

    private static func loadTunnelManager() async throws -> NETunnelProviderManager? {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        return managers.first { manager in
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
                return false
            }
            return proto.providerBundleIdentifier == SteerConstants.tunnelBundleIdentifier
        }
    }

    private static func ensureTunnelManager() async throws -> NETunnelProviderManager {
        let existing = try await loadTunnelManager()
        let manager = existing ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()

        let alreadyConfigured = existing != nil
            && manager.isEnabled
            && manager.localizedDescription == SteerConstants.vpnLocalizedDescription
            && proto.providerBundleIdentifier == SteerConstants.tunnelBundleIdentifier
            && proto.serverAddress == SteerConstants.vpnServerAddress
            && !proto.includeAllNetworks
            && proto.excludeLocalNetworks
            && !proto.enforceRoutes
        if alreadyConfigured {
            return manager
        }

        proto.providerBundleIdentifier = SteerConstants.tunnelBundleIdentifier
        proto.serverAddress = SteerConstants.vpnServerAddress
        // Keep captiveagent hotspot probes, Bonjour/mDNS, and directly attached
        // local networks outside the tunnel. (excludeAPNs / excludeCellularServices /
        // excludeDeviceCommunication only take effect when includeAllNetworks == true.)
        proto.includeAllNetworks = false
        proto.excludeLocalNetworks = true
        proto.enforceRoutes = false
        manager.protocolConfiguration = proto
        manager.localizedDescription = SteerConstants.vpnLocalizedDescription
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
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
