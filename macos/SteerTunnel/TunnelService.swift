// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import SystemConfiguration

// System extensions have a different home directory and run as root. Runtime
// session files live in a private per-user container (`Steer-<uid>/runtime`,
// deleted on stop). Only sing-box's cache (`cache.db`), bounded 24h logs
// (`logs/tunnel.log*`), and an explicit opt-in On-Demand snapshot (`ondemand.plist`,
// mode 0600, console-user bound) persist under `Steer-<uid>` (mode 0700).
final class TunnelService: NSObject, NSXPCListenerDelegate {
    static let shared = TunnelService()
    private let queue = DispatchQueue(label: SteerConstants.appBundleIdentifier + ".transfer")
    private var pending: (uid: uid_t, token: String, transfer: TunnelTransfer)?
    private var active: (uid: uid_t, paths: NEStoragePaths)?
    private var switching = false

    private struct PersistedOnDemand: Codable {
        let uid: uid_t
        let version: String
        let digest: String
        var armed: Bool
        let snapshot: TunnelSnapshot
        let legacyCache: Data?
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(TunnelIdentity.requirement(SteerConstants.appBundleIdentifier))
        connection.exportedInterface = NSXPCInterface(with: TunnelExchange.self)
        connection.exportedObject = Peer(uid: connection.effectiveUserIdentifier)
        connection.resume()
        return true
    }

    private final class Peer: NSObject, TunnelExchange {
        let uid: uid_t
        init(uid: uid_t) { self.uid = uid }
        func exchange(_ data: Data, reply: @escaping (Data?, String?) -> Void) {
            let server = TunnelService.shared
            server.queue.async {
                do {
                    guard data.count <= TunnelSnapshot.limit else { throw CocoaError(.fileReadTooLarge) }
                    let input = try PropertyListDecoder().decode(TunnelTransfer.self, from: data)
                    let output = try server.exchange(input, uid: self.uid)
                    reply(try PropertyListEncoder().encode(output), nil)
                } catch { reply(nil, error.localizedDescription) }
            }
        }
    }

    /// Returns the currently logged-in GUI console user's UID, or nil if at loginwindow / invalid.
    static func activeConsoleUID() -> uid_t? {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              !name.isEmpty, name != "loginwindow",
              uid != 0, uid != UInt32.max else {
            return nil
        }
        return uid
    }

    /// Guards `handleAppMessage` against Fast User Switching cross-user info disclosure.
    func isActiveForConsoleUser() -> Bool {
        queue.sync {
            guard let activeUID = active?.uid else { return false }
            return Self.activeConsoleUID() == activeUID
        }
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var st = stat()
        if lstat(url.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw POSIXError(.ENOTDIR)
            }
            if (st.st_mode & 0o777) != 0o700 {
                guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
            }
            return
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, chmod(url.path, 0o700) == 0 else {
            throw POSIXError(.EACCES)
        }
    }

    private func userDirectory(for uid: uid_t) throws -> URL {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let user = support.appendingPathComponent("Steer-\(uid)")
        try ensurePrivateDirectory(user)
        return user
    }

    private func logsDirectory(for uid: uid_t) throws -> URL {
        let dir = try userDirectory(for: uid).appendingPathComponent("logs", isDirectory: true)
        try ensurePrivateDirectory(dir)
        return dir
    }

    private func logFilePath(for uid: uid_t) throws -> String {
        try logsDirectory(for: uid).appendingPathComponent("tunnel.log", isDirectory: false).path
    }

    private func onDemandURL(for uid: uid_t) throws -> URL {
        try userDirectory(for: uid).appendingPathComponent("ondemand.plist")
    }

    private static func safeUnlink(_ path: String) throws {
        if Darwin.unlink(path) != 0 {
            let err = errno
            if err != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
        }
    }

    private static func readPrivateFile(at url: URL, maxBytes: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size >= 0,
              Int64(st.st_size) <= Int64(maxBytes) else {
            throw POSIXError(.EACCES)
        }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxBytes { throw CocoaError(.fileReadTooLarge) }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return data
    }

    private static func writePrivateFile(_ data: Data, to target: URL) throws {
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var committed = false
        defer {
            close(fd)
            if !committed { _ = Darwin.unlink(tmp.path) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        guard fsync(fd) == 0, Darwin.rename(tmp.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        committed = true
    }

    private static func currentBundleVersion() -> String? {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !v.isEmpty else { return nil }
        return v
    }

    private func exchange(_ input: TunnelTransfer, uid: uid_t) throws -> TunnelReceipt {
        guard let currentVersion = Self.currentBundleVersion(),
              uid != 0, uid != UInt32.max,
              !switching,
              active == nil || active?.uid == uid,
              input.version == currentVersion else {
            throw NSError(domain: "Steer", code: 3, userInfo: [NSLocalizedDescriptionKey: "请确认系统扩展版本匹配，且当前用户的连接切换已完成"])
        }
        switch input.resolvedOperation {
        case .clearOnDemand:
            let url = try onDemandURL(for: uid)
            try Self.safeUnlink(url.path)
            return TunnelReceipt()

        case .disarmOnDemand:
            let url = try onDemandURL(for: uid)
            if let data = try? Self.readPrivateFile(at: url, maxBytes: TunnelSnapshot.limit),
               var saved = try? PropertyListDecoder().decode(PersistedOnDemand.self, from: data),
               saved.uid == uid {
                saved.armed = false
                try Self.writePrivateFile(PropertyListEncoder().encode(saved), to: url)
            }
            return TunnelReceipt()

        case .purgeUserData:
            let userDir = try userDirectory(for: uid)
            try Self.safeUnlink(userDir.appendingPathComponent("ondemand.plist").path)
            try Self.safeUnlink(userDir.appendingPathComponent("cache.db").path)
            let logsDir = userDir.appendingPathComponent("logs", isDirectory: true)
            try Self.safeUnlink(logsDir.appendingPathComponent("tunnel.log").path)
            try Self.safeUnlink(logsDir.appendingPathComponent("tunnel.log.1").path)
            return TunnelReceipt()

        case .readLogs:
            let logPath = try logFilePath(for: uid)
            let req = NEOperationRequest(operation: "logs", paths: NEStoragePaths.resolve(overrideRoot: try userDirectory(for: uid), logPath: logPath))
            let data = try SteerNECoreBridge.invokeData(req)
            return TunnelReceipt(response: data)

        case .clearLogs:
            let logPath = try logFilePath(for: uid)
            if let paths = active?.paths {
                let req = NEOperationRequest(operation: "clear-logs", paths: paths)
                _ = try SteerNECoreBridge.tunnelControlData(req)
            } else {
                try Self.safeUnlink(logPath)
                try Self.safeUnlink(logPath + ".1")
            }
            return TunnelReceipt()

        case .syncOnDemand:
            guard let digest = input.digest, !digest.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try input.snapshot.validate(runtime: true)
            let userDir = try userDirectory(for: uid)
            let cacheURL = userDir.appendingPathComponent("cache.db")
            if !FileManager.default.fileExists(atPath: cacheURL.path), let legacy = input.legacyCache {
                try Self.writePrivateFile(legacy, to: cacheURL)
            }
            let record = PersistedOnDemand(
                uid: uid,
                version: currentVersion,
                digest: digest,
                armed: true,
                snapshot: input.snapshot,
                legacyCache: nil
            )
            let url = try onDemandURL(for: uid)
            try Self.writePrivateFile(PropertyListEncoder().encode(record), to: url)
            return TunnelReceipt()

        case .stage:
            try input.snapshot.validate(runtime: true)
            let token = UUID().uuidString
            pending = (uid, token, input)
            queue.asyncAfter(deadline: .now() + 45) { [weak self] in
                if self?.pending?.token == token { self?.pending = nil }
            }
            return TunnelReceipt(token: token)

        case .refresh:
            try input.snapshot.validate(runtime: false)
            guard let paths = active?.paths, pending == nil else { throw POSIXError(.EBUSY) }
            try input.snapshot.write(paths, runtime: false)
            var request = NEOperationRequest(operation: "subscription-fetch", paths: paths)
            request.tunnelConnected = true
            request.id = input.subscription
            let response = try SteerNECoreBridge.invokeData(request)
            return TunnelReceipt(snapshot: try .read(paths, runtime: false), response: response)
        }
    }

    func prepare(
        token: String,
        starting: Bool,
        onDemandUID: uid_t? = nil,
        onDemandArmed: Bool = false
    ) throws -> (NEStoragePaths, String) {
        try queue.sync {
            if !token.isEmpty {
                guard let item = pending, token == item.token, !switching,
                      starting == (active == nil), active == nil || active?.uid == item.uid else {
                    throw NSError(domain: "Steer", code: 1, userInfo: [NSLocalizedDescriptionKey: "请从 Steer 应用连接，以同步当前用户配置"])
                }
                pending = nil
                return try materializeAndPrepareLocked(
                    uid: item.uid,
                    snapshot: item.transfer.snapshot,
                    digest: item.transfer.digest,
                    legacyCache: item.transfer.legacyCache,
                    starting: starting,
                    forceEnabled: false
                )
            }

            // System-initiated On-Demand startup (options == nil): require active console user
            // match and armed 0600 per-user snapshot persisted via code-signed XPC.
            guard starting, active == nil, !switching,
                  onDemandArmed,
                  let uid = onDemandUID, uid != 0, uid != UInt32.max,
                  let consoleUID = Self.activeConsoleUID(), consoleUID == uid,
                  let currentVersion = Self.currentBundleVersion() else {
                throw NSError(domain: "Steer", code: 1, userInfo: [NSLocalizedDescriptionKey: "请从 Steer 应用连接，以同步当前用户配置"])
            }
            let url = try onDemandURL(for: uid)
            guard let data = try? Self.readPrivateFile(at: url, maxBytes: TunnelSnapshot.limit),
                  let saved = try? PropertyListDecoder().decode(PersistedOnDemand.self, from: data),
                  saved.uid == uid,
                  saved.armed,
                  saved.version == currentVersion else {
                throw NSError(domain: "Steer", code: 1, userInfo: [NSLocalizedDescriptionKey: "自动启停配置尚未同步、已暂停或已过期，请打开 Steer 应用重新应用自动启停规则"])
            }
            try saved.snapshot.validate(runtime: true)
            return try materializeAndPrepareLocked(
                uid: uid,
                snapshot: saved.snapshot,
                digest: saved.digest,
                legacyCache: saved.legacyCache,
                starting: true,
                forceEnabled: true
            )
        }
    }

    private func materializeAndPrepareLocked(
        uid: uid_t,
        snapshot: TunnelSnapshot,
        digest: String?,
        legacyCache: Data?,
        starting: Bool,
        forceEnabled: Bool
    ) throws -> (NEStoragePaths, String) {
        let paths: NEStoragePaths
        if let active {
            paths = active.paths
        } else {
            let fm = FileManager.default
            let user = try userDirectory(for: uid)
            let persistentLogPath = try logFilePath(for: uid)
            let root = user.appendingPathComponent("runtime")
            if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            paths = .resolve(overrideRoot: root, logPath: persistentLogPath)
            try paths.prepareContainerAndSeedGeoData()
            let cache = user.appendingPathComponent("cache.db")
            if !fm.fileExists(atPath: cache.path), let data = legacyCache {
                try Self.writePrivateFile(data, to: cache)
            }
            // Both ends are owned by the extension. Do not link to login-user paths.
            try fm.createSymbolicLink(at: URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("cache.db"),
                                      withDestinationURL: cache)
            active = (uid, paths)
        }
        switching = true
        do {
            try snapshot.write(paths, runtime: true)
            var request = NEOperationRequest(operation: "prepare-provider", paths: paths)
            request.expectedRevision = digest
            if forceEnabled { request.enabled = true }
            struct Response: Decodable { let prepare: NEPreparePayload?; let error: String? }
            let result = try JSONDecoder().decode(Response.self, from: SteerNECoreBridge.invokeData(request))
            guard let dir = result.prepare?.candidateGeneration else {
                throw NSError(domain: "Steer", code: 2, userInfo: [NSLocalizedDescriptionKey: result.error ?? "配置准备失败"])
            }
            return (paths, dir)
        } catch {
            switching = false
            if starting { clear() }
            throw error
        }
    }

    func completed() { queue.async { self.switching = false } }
    func stop() { queue.async { self.clear() } }

    private func clear() {
        // Delete only the ephemeral runtime directory; preserve `cache.db`,
        // `logs/tunnel.log*` (24h bounded), and `ondemand.plist` (until disabled/purged).
        if let paths = active?.paths { try? FileManager.default.removeItem(atPath: paths.rootDirectory) }
        pending = nil
        active = nil
        switching = false
    }
}
