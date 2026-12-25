// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(SteerShared)
import SteerShared
#endif

enum TunnelClient {
    private static func isTransientXPCError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && (ns.code == 4097 || ns.code == 4099)
    }

    private static func isMachServiceMissingError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == 4099
    }

    private static func friendlyXPCError(_ error: Error, connected: Bool) async -> Error {
        // Only reinterpret 4099 (Mach service unreachable). Preserve 4097 (interrupted),
        // which usually means the extension process terminated mid-request.
        guard isMachServiceMissingError(error) else { return error }
        if connected {
            return BackendClientError.processFailed(
                "系统扩展版本与 App 不一致（App 已更新）。请先断开再重新连接 Steer 以完成扩展更新。（\(error.localizedDescription)）"
            )
        }
        let status = await TunnelActivation.status()
        if status.state == .outdated {
            return BackendClientError.processFailed(
                "系统扩展版本与 App 不一致，请重新连接 Steer 以完成扩展更新。（\(error.localizedDescription)）"
            )
        }
        return BackendClientError.processFailed(
            "无法连接 Steer 系统扩展服务（macOS 尚未完成 Mach 服务注册）。请前往「网络与设置 → 系统组件」先卸载扩展再重新连接，或重启 Mac 后重试。（\(error.localizedDescription)）"
        )
    }

    static func exchange(
        _ input: TunnelTransfer,
        retryTransientXPC: Bool = false,
        connected: Bool = false,
        ignoreMissingService: Bool = false
    ) async throws -> TunnelReceipt {
        let delays: [UInt64] = retryTransientXPC ? [0, 350_000_000, 700_000_000] : [0]
        var lastError: Error?
        for delay in delays {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            do {
                return try await exchangeOnce(input)
            } catch {
                lastError = error
                if !retryTransientXPC || !isTransientXPCError(error) {
                    if ignoreMissingService && isMachServiceMissingError(error) {
                        return TunnelReceipt()
                    }
                    throw await friendlyXPCError(error, connected: connected)
                }
            }
        }
        if ignoreMissingService, let lastError, isMachServiceMissingError(lastError) {
            return TunnelReceipt()
        }
        throw await friendlyXPCError(lastError ?? BackendClientError.invalidResponse, connected: connected)
    }

    private static func exchangeOnce(_ input: TunnelTransfer) async throws -> TunnelReceipt {
        let data = try PropertyListEncoder().encode(input)
        guard data.count <= TunnelSnapshot.limit else { throw CocoaError(.fileReadTooLarge) }
        let connection = NSXPCConnection(machServiceName: SteerConstants.machService, options: .privileged)
        connection.setCodeSigningRequirement(TunnelIdentity.requirement(SteerConstants.tunnelBundleIdentifier))
        connection.remoteObjectInterface = NSXPCInterface(with: TunnelExchange.self)
        connection.resume()
        defer { connection.invalidate() }
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var waiting = true
            let finish: (Result<Data, Error>) -> Void = { result in
                lock.lock()
                let resume = waiting
                waiting = false
                lock.unlock()
                if resume { continuation.resume(with: result) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 65) {
                finish(.failure(BackendClientError.processFailed("系统扩展响应超时")))
            }
            guard let remote = connection.remoteObjectProxyWithErrorHandler({ finish(.failure($0)) }) as? TunnelExchange else {
                finish(.failure(BackendClientError.invalidResponse))
                return
            }
            remote.exchange(data) { result, error in
                if let result { finish(.success(result)) }
                else { finish(.failure(BackendClientError.processFailed(error ?? "系统扩展未返回数据"))) }
            }
        }
        return try PropertyListDecoder().decode(TunnelReceipt.self, from: response)
    }

    static func stage(_ paths: NEStoragePaths, digest: String?, starting: Bool = false) async throws -> (token: String, selection: Data?) {
        guard let digest, !digest.isEmpty else { throw BackendClientError.invalidResponse }
        let cache = URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("cache.db")
        var legacy: Data?
        if starting && !UserDefaults.standard.bool(forKey: "tunnel.cacheImported"),
           let info = try? cache.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 16 * 1024 * 1024 {
            legacy = try? Data(contentsOf: cache)
        }
        let input = try TunnelTransfer(operation: .stage, snapshot: .read(paths, runtime: true), digest: digest, legacyCache: legacy)
        guard let token = try await exchange(input, retryTransientXPC: starting, connected: !starting).token else { throw BackendClientError.invalidResponse }
        return (token, input.snapshot.files[TunnelSnapshot.selection])
    }

    static func syncOnDemand(_ paths: NEStoragePaths, digest: String) async throws {
        guard !digest.isEmpty else { throw BackendClientError.invalidResponse }
        var snapshot = try TunnelSnapshot.read(paths, runtime: true)
        // Strip one-shot offline preselection so On-Demand boots use persisted cache.db / defaults.
        snapshot.files.removeValue(forKey: TunnelSnapshot.selection)
        let cache = URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("cache.db")
        var legacy: Data?
        if !UserDefaults.standard.bool(forKey: "tunnel.cacheImported"),
           let info = try? cache.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 16 * 1024 * 1024 {
            legacy = try? Data(contentsOf: cache)
        }
        let input = TunnelTransfer(operation: .syncOnDemand, snapshot: snapshot, digest: digest, legacyCache: legacy)
        _ = try await exchange(input, retryTransientXPC: true, connected: false)
        if legacy != nil {
            UserDefaults.standard.set(true, forKey: "tunnel.cacheImported")
        }
    }

    static func disarmOnDemand(ignoreMissingService: Bool = false) async throws {
        let input = TunnelTransfer(operation: .disarmOnDemand)
        _ = try await exchange(input, retryTransientXPC: true, connected: false, ignoreMissingService: ignoreMissingService)
    }

    static func clearOnDemand(ignoreMissingService: Bool = false) async throws {
        let input = TunnelTransfer(operation: .clearOnDemand)
        _ = try await exchange(input, retryTransientXPC: true, connected: false, ignoreMissingService: ignoreMissingService)
    }

    static func purgeUserData(ignoreMissingService: Bool = false) async throws {
        let input = TunnelTransfer(operation: .purgeUserData)
        _ = try await exchange(input, retryTransientXPC: true, connected: false, ignoreMissingService: ignoreMissingService)
    }

    static func readLogs() async throws -> String {
        struct LogsPayload: Decodable { let logs: String }
        struct LogsEnvelope: Decodable { let ok: Bool; let payload: LogsPayload? }
        let input = TunnelTransfer(operation: .readLogs)
        let receipt = try await exchange(input, retryTransientXPC: false, connected: false, ignoreMissingService: true)
        guard let data = receipt.response else { return "" }
        let decoded = try JSONDecoder().decode(LogsEnvelope.self, from: data)
        guard decoded.ok else { return "" }
        return decoded.payload?.logs ?? ""
    }

    static func clearLogs(ignoreMissingService: Bool = false) async throws {
        let input = TunnelTransfer(operation: .clearLogs)
        _ = try await exchange(input, retryTransientXPC: true, connected: false, ignoreMissingService: ignoreMissingService)
    }

    static func refresh(_ paths: NEStoragePaths, subscription: String?) async throws -> Data {
        let input = try TunnelTransfer(operation: .refresh, snapshot: .read(paths, runtime: false), digest: nil, subscription: subscription)
        let receipt = try await exchange(input, connected: true)
        guard let response = receipt.response, let next = receipt.snapshot else { throw BackendClientError.invalidResponse }
        try merge(paths, expected: input.snapshot, next: next)
        return response
    }

    static func merge(_ paths: NEStoragePaths, expected: TunnelSnapshot, next: TunnelSnapshot) throws {
        let fd = open(paths.runDirectory + "/operation.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0, try TunnelSnapshot.read(paths, runtime: false) == expected else {
            throw BackendClientError.processFailed("订阅同步期间配置有变动，已保留本机修改，请重新同步")
        }
        do { try next.write(paths, runtime: false, replacing: expected) }
        catch {
            try? expected.write(paths, runtime: false)
            throw error
        }
    }
}
