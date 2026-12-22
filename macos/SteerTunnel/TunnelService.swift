// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// System extensions have a different home directory and run as root. The only
// session files live in a private container. Only sing-box's cache persists.
final class TunnelService: NSObject, NSXPCListenerDelegate {
    static let shared = TunnelService()
    private let queue = DispatchQueue(label: SteerConstants.appBundleIdentifier + ".transfer")
    private var pending: (uid: uid_t, token: String, transfer: TunnelTransfer)?
    private var active: (uid: uid_t, paths: NEStoragePaths)?
    private var switching = false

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

    private func exchange(_ input: TunnelTransfer, uid: uid_t) throws -> TunnelReceipt {
        guard uid != 0, !switching, active == nil || active?.uid == uid,
              input.version == Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw NSError(domain: "Steer", code: 3, userInfo: [NSLocalizedDescriptionKey: "请确认系统扩展版本匹配，且当前用户的连接切换已完成"])
        }
        try input.snapshot.validate(runtime: input.digest != nil)
        if input.digest != nil {
            let token = UUID().uuidString
            pending = (uid, token, input)
            queue.asyncAfter(deadline: .now() + 45) { [weak self] in
                if self?.pending?.token == token { self?.pending = nil }
            }
            return TunnelReceipt(token: token)
        }
        guard let paths = active?.paths, pending == nil else { throw POSIXError(.EBUSY) }
        try input.snapshot.write(paths, runtime: false)
        var request = NEOperationRequest(operation: "subscription-fetch", paths: paths)
        request.tunnelConnected = true
        request.id = input.subscription
        let response = try SteerNECoreBridge.invokeData(request)
        return TunnelReceipt(snapshot: try .read(paths, runtime: false), response: response)
    }

    func prepare(token: String, starting: Bool) throws -> (NEStoragePaths, String) {
        try queue.sync {
            guard let item = pending, token == item.token, !switching,
                  starting == (active == nil), active == nil || active?.uid == item.uid else {
                throw NSError(domain: "Steer", code: 1, userInfo: [NSLocalizedDescriptionKey: "请从 Steer 应用连接，以同步当前用户配置"])
            }
            pending = nil
            let paths: NEStoragePaths
            if let active {
                paths = active.paths
            } else {
                let fm = FileManager.default
                let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let user = support.appendingPathComponent("Steer-\(item.uid)")
                try fm.createDirectory(at: user, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let root = user.appendingPathComponent("runtime")
                if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
                try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                paths = .resolve(overrideRoot: root)
                try paths.prepareContainerAndSeedGeoData()
                let cache = user.appendingPathComponent("cache.db")
                if !fm.fileExists(atPath: cache.path), let data = item.transfer.legacyCache {
                    try data.write(to: cache, options: .atomic)
                }
                // Both ends are owned by the extension. Do not link to login-user paths.
                try fm.createSymbolicLink(at: URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("cache.db"),
                                          withDestinationURL: cache)
                active = (item.uid, paths)
            }
            switching = true
            do {
                try item.transfer.snapshot.write(paths, runtime: true)
                var request = NEOperationRequest(operation: "prepare-provider", paths: paths)
                request.expectedRevision = item.transfer.digest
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
    }

    func completed() { queue.async { self.switching = false } }
    func stop() { queue.async { self.clear() } }

    private func clear() {
        if let paths = active?.paths { try? FileManager.default.removeItem(atPath: paths.rootDirectory) }
        pending = nil
        active = nil
        switching = false
    }
}
