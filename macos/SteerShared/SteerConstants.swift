// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum SteerConstants {
    public static func setting(_ key: String, fallback: String = "") -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.contains("$(") else { return fallback }
        return value
    }
    public static let appBundleIdentifier = setting("SteerAppIdentifier", fallback: "org.example.steer")
    public static let tunnelBundleIdentifier = setting("SteerTunnelIdentifier", fallback: appBundleIdentifier + ".packet-tunnel")
    public static let appGroupIdentifier = setting("SteerAppGroup", fallback: "group." + appBundleIdentifier)
    public static let teamIdentifier = setting("SteerTeamIdentifier")
    public static let vpnLocalizedDescription = "Steer"
    public static let vpnServerAddress = "Steer Packet Tunnel"
    public static let bundleVersion = setting("CFBundleVersion", fallback: "1")
    public static let candidateOptionKey = "SteerSessionToken"
    public static let onDemandOwnerUIDKey = "SteerOnDemandOwnerUID"
    public static let onDemandArmedKey = "SteerOnDemandArmed"
    public static let systemExtensionPath = "Contents/Library/SystemExtensions/" + tunnelBundleIdentifier + ".systemextension"
    // Single source of truth: read NEMachServiceName from our own Info.plist (extension)
    // or the embedded system extension's Info.plist (host app), falling back to the
    // build-versioned convention only in unbundled test binaries.
    public static let machService = resolvedMachService(in: .main)

    private static func declaredMachService(in bundle: Bundle) -> String? {
        guard let ne = bundle.object(forInfoDictionaryKey: "NetworkExtension") as? [String: Any],
              let name = ne["NEMachServiceName"] as? String,
              !name.isEmpty, !name.contains("$(") else { return nil }
        return name
    }

    public static func resolvedMachService(in bundle: Bundle) -> String {
        if let own = declaredMachService(in: bundle) {
            return own
        }
        let embeddedURL = bundle.bundleURL.appendingPathComponent(systemExtensionPath)
        if let embedded = Bundle(url: embeddedURL),
           let name = declaredMachService(in: embedded) {
            return name
        }
        return appGroupIdentifier + ".tunnel." + bundleVersion
    }
    public static let legacySupportDirectory = "/Library/Application Support/Steer"
    public static let errorRevisionConflict = "REVISION_CONFLICT"
    public static let errorTunnelFatal = "TUNNEL_FATAL"
}

public struct NEStoragePaths: Codable, Sendable, Equatable {
    public let rootDirectory: String
    public let configPath: String
    public let stateDirectory: String
    public let runDirectory: String
    public let geoDataDirectory: String
    public let logPath: String
    public let legacySupportDirectory: String

    enum CodingKeys: String, CodingKey {
        case rootDirectory = "root_directory"
        case configPath = "config_path"
        case stateDirectory = "state_directory"
        case runDirectory = "run_directory"
        case geoDataDirectory = "geodata_directory"
        case logPath = "log_path"
        case legacySupportDirectory = "legacy_support_directory"
    }

    public static let shared = resolve()

    public static func resolve(
        overrideRoot: URL? = nil,
        legacySupportDirectory: String? = nil,
        logPath: String? = nil
    ) -> NEStoragePaths {
        let fm = FileManager.default
        let baseURL: URL
        let defaultLegacyDir: String
        if let overrideRoot {
            baseURL = overrideRoot
            defaultLegacyDir = ""
        } else if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: SteerConstants.appGroupIdentifier) {
            baseURL = groupURL.appendingPathComponent("Library/Application Support/Steer", isDirectory: true)
            defaultLegacyDir = SteerConstants.legacySupportDirectory
        } else {
            baseURL = fm.temporaryDirectory.appendingPathComponent(SteerConstants.appBundleIdentifier, isDirectory: true)
            defaultLegacyDir = ""
        }

        let runURL = baseURL.appendingPathComponent("run", isDirectory: true)
        return NEStoragePaths(
            rootDirectory: baseURL.path,
            configPath: baseURL.appendingPathComponent("config/config.json", isDirectory: false).path,
            stateDirectory: baseURL.appendingPathComponent("state", isDirectory: true).path,
            runDirectory: runURL.path,
            geoDataDirectory: baseURL.appendingPathComponent("geodata-seed", isDirectory: true).path,
            logPath: logPath ?? runURL.appendingPathComponent("logs/tunnel.log", isDirectory: false).path,
            legacySupportDirectory: legacySupportDirectory ?? defaultLegacyDir
        )
    }

    /// Ensures the App Group directories exist and synchronizes bundled Geo SRS
    /// seed data when the App or Extension bundle carries a newer manifest.
    public func prepareContainerAndSeedGeoData(bundle: Bundle = .main) throws {
        let fm = FileManager.default
        for directory in [
            (configPath as NSString).deletingLastPathComponent,
            stateDirectory,
            runDirectory,
            (logPath as NSString).deletingLastPathComponent,
        ] {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        guard let bundledGeo = Self.locateBundledGeoSeed(in: bundle) else {
            return
        }
        let bundledManifest = bundledGeo.appendingPathComponent("manifest.json")
        let targetGeo = URL(fileURLWithPath: geoDataDirectory, isDirectory: true)
        let targetManifest = targetGeo.appendingPathComponent("manifest.json")
        if let existingData = try? Data(contentsOf: targetManifest),
           let bundledData = try? Data(contentsOf: bundledManifest),
           Self.keepInstalledSeed(existing: existingData, bundled: bundledData) {
            return
        }

        let stagingURL = URL(fileURLWithPath: rootDirectory, isDirectory: true)
            .appendingPathComponent(".geodata-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingURL) }
        try fm.copyItem(at: bundledGeo, to: stagingURL)
        if fm.fileExists(atPath: targetGeo.path) {
            _ = try fm.replaceItemAt(targetGeo, withItemAt: stagingURL)
        } else {
            try fm.moveItem(at: stagingURL, to: targetGeo)
        }
    }

    static func keepInstalledSeed(existing: Data, bundled: Data) -> Bool {
        if existing == bundled { return true }
        struct Manifest: Decodable {
            struct Upstream: Decodable { let version: String }
            let upstream: Upstream
        }
        func version(_ data: Data) -> String? {
            guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
            let value = manifest.upstream.version
            guard value.utf8.count == 12, value.allSatisfy({ $0.isNumber }) else { return nil }
            return value
        }
        guard let local = version(existing), let source = version(bundled) else { return false }
        return local >= source
    }

    private static func locateBundledGeoSeed(in bundle: Bundle) -> URL? {
        if let direct = bundle.resourceURL?.appendingPathComponent("geodata-seed", isDirectory: true),
           FileManager.default.fileExists(atPath: direct.appendingPathComponent("manifest.json").path) {
            return direct
        }
        let hostResources = bundle.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/geodata-seed", isDirectory: true)
        if FileManager.default.fileExists(atPath: hostResources.appendingPathComponent("manifest.json").path) {
            return hostResources
        }
        return nil
    }
}
