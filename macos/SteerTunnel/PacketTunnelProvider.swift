// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import Network
import NetworkExtension

@objc(PacketTunnelProvider)
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let workerQueue = DispatchQueue(label: SteerConstants.tunnelBundleIdentifier)
    private var pathMonitor: NWPathMonitor?
    private var runtimePaths: NEStoragePaths?
    private var appliedSettings: NENetworkSettingsPayload?

    private struct CoreEnvelope: Decodable {
        let ok: Bool
        let payload: NENetworkSettingsPayload?
        let prepare: NEPreparePayload?
        let errorCode: String?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case ok, payload, error, prepare
            case errorCode = "error_code"
        }
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let token = (options?[SteerConstants.candidateOptionKey] as? String) ?? ""
        let providerConfig = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let onDemandUID: uid_t? = (providerConfig?[SteerConstants.onDemandOwnerUIDKey] as? NSNumber)
            .flatMap { num -> uid_t? in
                guard let u = UInt32(exactly: num.int64Value), u != 0, u != UInt32.max else { return nil }
                return u
            }
        let onDemandArmed = (providerConfig?[SteerConstants.onDemandArmedKey] as? Bool) ?? false
        workerQueue.async {
            let finish: (Error?) -> Void = { error in
                if error != nil {
                    self.runtimePaths = nil
                    TunnelService.shared.stop()
                } else {
                    TunnelService.shared.completed()
                }
                completionHandler(error)
            }
            do {
                let (paths, candidateOption) = try TunnelService.shared.prepare(
                    token: token,
                    starting: true,
                    onDemandUID: onDemandUID,
                    onDemandArmed: onDemandArmed
                )
                self.runtimePaths = paths
                let netSettingsPayload = try self.loadNetworkSettingsPayload(paths: paths, candidateDir: candidateOption)
                let neSettings = Self.buildPacketTunnelSettings(from: netSettingsPayload)

                self.setTunnelNetworkSettings(neSettings) { error in
                    if let error {
                        finish(error)
                        return
                    }
                    self.workerQueue.async {
                        self.appliedSettings = netSettingsPayload
                        do {
                            let startReq = NETunnelStartRequest(paths: paths, candidateDir: candidateOption)
                            let responseData = try SteerNECoreBridge.tunnelStartData(startReq)
                            let envelope = try JSONDecoder().decode(CoreEnvelope.self, from: responseData)
                            guard envelope.ok else {
                                finish(Self.makeError(envelope.error ?? "sing-box 隧道启动失败"))
                                return
                            }
                            self.startPathMonitoring()
                            finish(nil)
                        } catch {
                            finish(error)
                        }
                    }
                }
            } catch {
                finish(error)
            }
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        workerQueue.async {
            self.runtimePaths = nil
            self.stopPathMonitoring()
            _ = SteerNECoreBridge.tunnelStopData()
            TunnelService.shared.stop()
            self.appliedSettings = nil
            completionHandler()
        }
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        workerQueue.async {
            do {
                guard let paths = self.runtimePaths else { throw POSIXError(.ENOTCONN) }
                guard TunnelService.shared.isActiveForConsoleUser() else { throw POSIXError(.EACCES) }
                var incoming = try JSONDecoder().decode(NEOperationRequest.self, from: messageData)
                let token = incoming.id
                incoming.paths = paths
                incoming.candidateDir = nil
                incoming.downloadPath = nil
                let request = incoming
                if ["delay-test", "wireguard-probe", "domain-live", "smart-switch-probe", "smart-switch-trigger"].contains(request.operation) {
                    // The tunnel manager snapshots live state under its mutex. Keep
                    // network I/O off the queue that handles switching and status.
                    DispatchQueue.global(qos: .utility).async {
                        do {
                            completionHandler?(try SteerNECoreBridge.tunnelControlData(request))
                        } catch {
                            completionHandler?(Self.encodeErrorReply(error.localizedDescription))
                        }
                    }
                    return
                }
                if request.operation == "reload" {
                    let (_, dir) = try TunnelService.shared.prepare(token: token ?? "", starting: false)
                    self.handleTransactionalReload(candidateDir: dir, unchanged: request.unchanged ?? false) { result in
                        TunnelService.shared.completed()
                        completionHandler?(result)
                    }
                    return
                }
                guard ["status", "logs", "clear-logs", "loaded-configuration", "telemetry", "close-connection", "select-proxy"]
                    .contains(request.operation) else { throw POSIXError(.EPERM) }
                let replyData = try SteerNECoreBridge.tunnelControlData(request)
                completionHandler?(replyData)
            } catch {
                completionHandler?(Self.encodeErrorReply(error.localizedDescription))
            }
        }
    }

    private func handleTransactionalReload(
        candidateDir: String,
        unchanged: Bool,
        completionHandler: ((Data?) -> Void)?
    ) {
        guard !candidateDir.isEmpty else {
            completionHandler?(Self.encodeErrorReply("缺少准备好的候选配置目录"))
            return
        }
        do {
            let settingsURL = URL(fileURLWithPath: candidateDir).appendingPathComponent("network-settings.json")
            let rawSettings = try Data(contentsOf: settingsURL)
            let updatedSettings = try JSONDecoder().decode(NENetworkSettingsPayload.self, from: rawSettings)

            let previousSettings = self.appliedSettings
            if updatedSettings != previousSettings {
                let neSettings = Self.buildPacketTunnelSettings(from: updatedSettings)
                self.setTunnelNetworkSettings(neSettings) { err in
                    self.workerQueue.async {
                        if let err {
                            var failReq = NEOperationRequest(operation: "fail-reload")
                            failReq.candidateDir = candidateDir
                            failReq.tunnelError = "更新系统网络路由失败：\(err.localizedDescription)"
                            let failData = (try? SteerNECoreBridge.tunnelControlData(failReq))
                                ?? Self.encodeErrorReply("更新系统网络路由失败：\(err.localizedDescription)")
                            completionHandler?(failData)
                            return
                        }
                        self.appliedSettings = updatedSettings
                        self.commitPreparedReload(
                            candidateDir: candidateDir,
                            unchanged: unchanged,
                            previousSettings: previousSettings,
                            didMutateNetworkSettings: true,
                            completionHandler: completionHandler
                        )
                    }
                }
                return
            }

            commitPreparedReload(
                candidateDir: candidateDir,
                unchanged: unchanged,
                previousSettings: previousSettings,
                didMutateNetworkSettings: false,
                completionHandler: completionHandler
            )
        } catch {
            var failReq = NEOperationRequest(operation: "fail-reload")
            failReq.candidateDir = candidateDir
            failReq.tunnelError = error.localizedDescription
            let failData = (try? SteerNECoreBridge.tunnelControlData(failReq))
                ?? Self.encodeErrorReply(error.localizedDescription)
            completionHandler?(failData)
        }
    }

    private func commitPreparedReload(
        candidateDir: String,
        unchanged: Bool,
        previousSettings: NENetworkSettingsPayload?,
        didMutateNetworkSettings: Bool,
        completionHandler: ((Data?) -> Void)?
    ) {
        do {
            var commitReq = NEOperationRequest(operation: "commit-reload")
            commitReq.candidateDir = candidateDir
            commitReq.unchanged = unchanged
            let commitData = try SteerNECoreBridge.tunnelControlData(commitReq)
            let commitEnv = try JSONDecoder().decode(CoreEnvelope.self, from: commitData)

            if !commitEnv.ok {
                if commitEnv.errorCode == SteerConstants.errorTunnelFatal {
                    self.stopPathMonitoring()
                    completionHandler?(commitData)
                    self.cancelTunnelWithError(Self.makeError(commitEnv.error ?? "重载失败且无法恢复旧配置"))
                    return
                }
                if didMutateNetworkSettings, let previousSettings {
                    let rollbackNE = Self.buildPacketTunnelSettings(from: previousSettings)
                    self.setTunnelNetworkSettings(rollbackNE) { rbErr in
                        self.workerQueue.async {
                            if rbErr == nil {
                                self.appliedSettings = previousSettings
                            }
                            completionHandler?(commitData)
                        }
                    }
                    return
                }
            }
            completionHandler?(commitData)
        } catch {
            completionHandler?(Self.encodeErrorReply(error.localizedDescription))
        }
    }

    private func loadNetworkSettingsPayload(paths: NEStoragePaths, candidateDir: String) throws -> NENetworkSettingsPayload {
        var req = NEOperationRequest(operation: "start-network-settings", paths: paths)
        if !candidateDir.isEmpty {
            req.candidateDir = candidateDir
        }
        let data = try SteerNECoreBridge.invokeData(req)
        let envelope = try JSONDecoder().decode(CoreEnvelope.self, from: data)
        guard envelope.ok, let payload = envelope.payload else {
            throw Self.makeError(envelope.error ?? "无法生成 Network Extension 路由设置")
        }
        return payload
    }

    override func wake() {
        workerQueue.async { [weak self] in
            guard let self, self.pathMonitor != nil else { return }
            // Even the same address can now be behind a different gateway.
            // Invalidate only the embedded engine's path, never cycle the VPN.
            SteerNECoreBridge.updateDefaultInterface(name: "", index: 0)
            self.startPathMonitoring()
        }
    }

    private func startPathMonitoring() {
        stopPathMonitoring()
        // Exclude virtual tunnel interfaces (.other) so the WAN monitor always
        // tracks the underlying physical interface even while utun is active.
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.pathMonitor === monitor else { return }
            let candidates = path.availableInterfaces.filter(Self.isEligibleWANInterface)
            let active = candidates.first { path.usesInterfaceType($0.type) }
            let candidate = path.status == .satisfied ? (active ?? candidates.first) : nil
            let name = candidate?.name ?? ""
            let index = name.isEmpty ? 0 : Int(if_nametoindex(name))
            SteerNECoreBridge.updateDefaultInterface(name: name, index: index)
        }
        pathMonitor = monitor
        monitor.start(queue: workerQueue)
    }

    private func stopPathMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// Never bind outgoing proxy sockets onto AirDrop/Continuity peer-to-peer
    /// interfaces (awdl0, llw0, p2p*, anpi*) or virtual tunnels.
    private static func isEligibleWANInterface(_ iface: NWInterface) -> Bool {
        switch iface.type {
        case .wifi, .wiredEthernet, .cellular:
            break
        default:
            return false
        }
        let excludedPrefixes = ["utun", "lo", "awdl", "nan", "llw", "p2p", "anpi", "bridge", "ap", "gif", "stf"]
        return !excludedPrefixes.contains { iface.name.hasPrefix($0) }
    }

    private static func buildPacketTunnelSettings(from payload: NENetworkSettingsPayload) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: payload.tunnelRemoteAddress)
        settings.mtu = NSNumber(value: payload.mtu)

        let ipv4 = NEIPv4Settings(addresses: payload.ipv4Addresses, subnetMasks: payload.ipv4SubnetMasks)
        ipv4.includedRoutes = payload.ipv4IncludedRoutes.filter { !$0.isLoopback }.map {
            $0.isDefault
                ? NEIPv4Route.default()
                : NEIPv4Route(destinationAddress: $0.destinationAddress, subnetMask: $0.subnetMask)
        }
        ipv4.excludedRoutes = payload.ipv4ExcludedRoutes.filter { !$0.isLoopback && !$0.isUnspecified }.map {
            NEIPv4Route(destinationAddress: $0.destinationAddress, subnetMask: $0.subnetMask)
        }
        settings.ipv4Settings = ipv4

        let prefixes = payload.ipv6PrefixLengths.map { NSNumber(value: $0) }
        let ipv6 = NEIPv6Settings(addresses: payload.ipv6Addresses, networkPrefixLengths: prefixes)
        ipv6.includedRoutes = payload.ipv6IncludedRoutes.filter { !$0.isLoopback }.map {
            $0.isDefault
                ? NEIPv6Route.default()
                : NEIPv6Route(
                    destinationAddress: $0.destinationAddress,
                    networkPrefixLength: NSNumber(value: $0.networkPrefixLength)
                )
        }
        ipv6.excludedRoutes = payload.ipv6ExcludedRoutes.filter { !$0.isLoopback && !$0.isUnspecified }.map {
            NEIPv6Route(
                destinationAddress: $0.destinationAddress,
                networkPrefixLength: NSNumber(value: $0.networkPrefixLength)
            )
        }
        settings.ipv6Settings = ipv6

        let dns = NEDNSSettings(servers: payload.dnsServers)
        dns.matchDomains = payload.matchDomains
        settings.dnsSettings = dns

        return settings
    }

    private static func encodeErrorReply(_ message: String) -> Data {
        struct ErrorReply: Encodable {
            let schema_version = 1
            let ok = false
            let applied = false
            let error: String
        }
        return try! JSONEncoder().encode(ErrorReply(error: message))
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(
            domain: SteerConstants.tunnelBundleIdentifier,
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
