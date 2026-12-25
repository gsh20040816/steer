// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@objc(SteerTunnelExchange)
public protocol TunnelExchange {
    func exchange(_ data: Data, reply: @escaping (Data?, String?) -> Void)
}

public enum TunnelIdentity {
    public static func requirement(_ identifier: String) -> String {
        let team = SteerConstants.teamIdentifier
        guard team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              identifier.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else { return "never" }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

// No URLs, paths to generations or executable settings cross the privilege boundary.
public struct TunnelSnapshot: Codable, Equatable, Sendable {
    public static let limit = 64 * 1024 * 1024
    public var files: [String: Data]
    public init(files: [String: Data] = [:]) {
        self.files = files
    }
    public static let config = "config/config.json"
    public static let selection = "state/next-exits-v1.json"
    private static let states = ["state/subscriptions", "state/subscription-nodes"]

    public static func allowed(_ key: String, runtime: Bool) -> Bool {
        if key == config { return true }
        if runtime && [selection, "geodata-seed/manifest.json"].contains(key) { return true }
        guard !key.contains("\0"), let slash = key.lastIndex(of: "/") else { return false }
        let dir = String(key[..<slash])
        let name = key[key.index(after: slash)...]
        guard !name.hasPrefix("."), name.utf8.count <= 255, !name.contains(":") else { return false }
        if runtime && dir == "geodata-seed/rules" {
            return name.hasPrefix("steer-geo") && name.hasSuffix(".srs")
        }
        return states.contains(dir) && name.hasSuffix(".json")
    }

    public func validate(runtime: Bool) throws {
        guard files.count <= 12000, files[Self.config]?.isEmpty == false,
              files.keys.allSatisfy({ Self.allowed($0, runtime: runtime) }),
              files.values.reduce(0, { $0 + $1.count }) <= Self.limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    public static func read(_ paths: NEStoragePaths, runtime: Bool) throws -> Self {
        let root = URL(fileURLWithPath: paths.rootDirectory)
        let fm = FileManager.default
        var files = [String: Data]()
        var remaining = limit
        func add(_ key: String) throws {
            let url = root.appendingPathComponent(key)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  (info.fileSize ?? Int.max) <= remaining else { throw CocoaError(.fileReadTooLarge) }
            let data = try Data(contentsOf: url)
            remaining -= data.count
            files[key] = data
        }
        try add(config)
        if runtime {
            for key in [selection, "geodata-seed/manifest.json"] where fm.fileExists(atPath: root.appendingPathComponent(key).path) {
                try add(key)
            }
        }
        for dir in states + (runtime ? ["geodata-seed/rules"] : []) {
            let url = root.appendingPathComponent(dir)
            guard fm.fileExists(atPath: url.path) else { continue }
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileReadNoPermission)
            }
            for name in try fm.contentsOfDirectory(atPath: url.path) {
                let key = dir + "/" + name
                if allowed(key, runtime: runtime) { try add(key) }
            }
        }
        let snapshot = Self(files: files)
        try snapshot.validate(runtime: runtime)
        return snapshot
    }

    public func write(_ paths: NEStoragePaths, runtime: Bool, replacing old: Self? = nil) throws {
        try validate(runtime: runtime)
        let fm = FileManager.default
        let root = URL(fileURLWithPath: paths.rootDirectory)
        let previous = try old ?? Self.readIfPresent(paths, runtime: runtime)
        try previous?.validate(runtime: runtime)
        let removed = Set(previous?.files.keys.map { $0 } ?? []).subtracting(files.keys)
        for key in files.keys.sorted() where files[key] != previous?.files[key] {
            let url = root.appendingPathComponent(key)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try files[key]?.write(to: url, options: .atomic)
        }
        for key in removed { try fm.removeItem(at: root.appendingPathComponent(key)) }
    }

    private static func readIfPresent(_ paths: NEStoragePaths, runtime: Bool) throws -> Self? {
        guard FileManager.default.fileExists(atPath: paths.configPath) else { return nil }
        return try read(paths, runtime: runtime)
    }
}

public struct TunnelTransfer: Codable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case stage
        case refresh
        case syncOnDemand
        case disarmOnDemand
        case clearOnDemand
        case purgeUserData
        case readLogs
        case clearLogs
    }

    public let operation: Operation?
    public let snapshot: TunnelSnapshot
    public let digest: String?
    public let subscription: String?
    public let version: String
    public let legacyCache: Data?

    public var resolvedOperation: Operation {
        if let operation { return operation }
        return digest != nil ? .stage : .refresh
    }

    public init(
        operation: Operation? = nil,
        snapshot: TunnelSnapshot = TunnelSnapshot(files: [:]),
        digest: String? = nil,
        subscription: String? = nil,
        legacyCache: Data? = nil
    ) {
        self.operation = operation
        self.snapshot = snapshot
        self.digest = digest
        self.subscription = subscription
        self.legacyCache = legacyCache
        version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
}

public struct TunnelReceipt: Codable, Sendable {
    public var token: String?
    public var snapshot: TunnelSnapshot?
    public var response: Data?

    public init(token: String? = nil, snapshot: TunnelSnapshot? = nil, response: Data? = nil) {
        self.token = token
        self.snapshot = snapshot
        self.response = response
    }
}
