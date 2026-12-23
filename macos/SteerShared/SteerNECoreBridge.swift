// SPDX-License-Identifier: GPL-3.0-or-later

import CSteerNE
import Dispatch
import Foundation
import Network

public struct NERouteIPv4Payload: Codable, Sendable, Equatable {
    public let destinationAddress: String
    public let subnetMask: String

    // macOS owns lo0 and rejects 127/8 destinations in NEIPv4Settings.
    // Filter only at the OS boundary, including previously saved plans.
    public var isLoopback: Bool { destinationAddress.hasPrefix("127.") }

    public var isDefault: Bool {
        isUnspecified && IPv4Address(subnetMask) == IPv4Address.any
    }

    // Excluding any prefix covering 0.0.0.0 (such as 0.0.0.0/8) causes macOS
    // NECP to divert wildcard-bound sockets (bind("0.0.0.0", 0)) onto the
    // physical interface.
    public var isUnspecified: Bool {
        IPv4Address(destinationAddress) == IPv4Address.any
    }

    enum CodingKeys: String, CodingKey {
        case destinationAddress = "destination_address"
        case subnetMask = "subnet_mask"
    }
}

public struct NERouteIPv6Payload: Codable, Sendable, Equatable {
    public let destinationAddress: String
    public let networkPrefixLength: Int

    // macOS owns lo0 and handles ::1/128 directly; filter at the OS boundary,
    // including previously saved plans.
    public var isLoopback: Bool {
        IPv6Address(destinationAddress) == IPv6Address.loopback
    }

    public var isDefault: Bool {
        isUnspecified && networkPrefixLength == 0
    }

    // Excluding any prefix covering :: (such as ::/128 or ::/127) causes macOS
    // NECP to divert IPv6 wildcard-bound sockets (bind("::", 0)) onto the
    // physical interface.
    public var isUnspecified: Bool {
        IPv6Address(destinationAddress) == IPv6Address.any
    }

    enum CodingKeys: String, CodingKey {
        case destinationAddress = "destination_address"
        case networkPrefixLength = "network_prefix_length"
    }
}

public struct NENetworkSettingsPayload: Codable, Sendable, Equatable {
    public let capturePrivateRules: Bool?
    public let tunnelRemoteAddress: String
    public let mtu: Int
    public let ipv4Addresses: [String]
    public let ipv4SubnetMasks: [String]
    public let ipv4IncludedRoutes: [NERouteIPv4Payload]
    public let ipv4ExcludedRoutes: [NERouteIPv4Payload]
    public let ipv6Addresses: [String]
    public let ipv6PrefixLengths: [Int]
    public let ipv6IncludedRoutes: [NERouteIPv6Payload]
    public let ipv6ExcludedRoutes: [NERouteIPv6Payload]
    public let dnsServers: [String]
    public let matchDomains: [String]

    enum CodingKeys: String, CodingKey {
        case capturePrivateRules = "capture_private_rules"
        case tunnelRemoteAddress = "tunnel_remote_address"
        case mtu
        case ipv4Addresses = "ipv4_addresses"
        case ipv4SubnetMasks = "ipv4_subnet_masks"
        case ipv4IncludedRoutes = "ipv4_included_routes"
        case ipv4ExcludedRoutes = "ipv4_excluded_routes"
        case ipv6Addresses = "ipv6_addresses"
        case ipv6PrefixLengths = "ipv6_prefix_lengths"
        case ipv6IncludedRoutes = "ipv6_included_routes"
        case ipv6ExcludedRoutes = "ipv6_excluded_routes"
        case dnsServers = "dns_servers"
        case matchDomains = "match_domains"
    }
}

public struct NEPreparePayload: Decodable, Sendable {
    public let enabled: Bool
    public let candidateGeneration: String?
    public let generationID: String?
    public let intentDigest: String?
    public let runtimeDigest: String?
    public let unchanged: Bool
    public let networkSettings: NENetworkSettingsPayload?
    public let configDocument: String?

    enum CodingKeys: String, CodingKey {
        case enabled
        case candidateGeneration = "candidate_generation"
        case generationID = "generation_id"
        case intentDigest = "intent_digest"
        case runtimeDigest = "runtime_digest"
        case unchanged
        case networkSettings = "network_settings"
        case configDocument = "config_document"
    }
}

public struct NEOperationRequest: Codable, Sendable {
    public var operation: String
    public var paths: NEStoragePaths
    public var document: String?
    public var downloadPath: String?
    public var expectedRevision: String?
    public var id: String?
    public var kind: String?
    public var nodeID: String?
    public var routeID: String?
    public var connectionID: String?
    public var group: String?
    public var target: String?
    public var addresses: [String]?
    public var port: UInt16?
    public var querySystem: Bool?
    public var timeoutMS: Int?
    public var download: Bool?
    public var enabled: Bool?
    public var tunnelConnected: Bool?
    public var tunnelError: String?
    public var applied: Bool?
    public var restarted: Bool?
    public var unchanged: Bool?
    public var candidateDir: String?

    enum CodingKeys: String, CodingKey {
        case downloadPath = "download_path"
        case operation, paths, document, id, kind, group, target, download, enabled, applied, restarted, unchanged, addresses
        case expectedRevision = "expected_revision"
        case nodeID = "node_id"
        case routeID = "route_id"
        case connectionID = "connection_id"
        case port
        case querySystem = "query_system"
        case timeoutMS = "timeout_ms"
        case tunnelConnected = "tunnel_connected"
        case tunnelError = "tunnel_error"
        case candidateDir = "candidate_dir"
    }

    public init(operation: String, paths: NEStoragePaths = .shared) {
        self.operation = operation
        self.paths = paths
    }
}

public struct NETunnelStartRequest: Encodable, Sendable {
    public let paths: NEStoragePaths
    public let candidateDir: String

    enum CodingKeys: String, CodingKey {
        case paths
        case candidateDir = "candidate_dir"
    }

    public init(paths: NEStoragePaths, candidateDir: String = "") {
        self.paths = paths
        self.candidateDir = candidateDir
    }
}

public enum SteerNECoreBridge {
    private static let cgoQueue = DispatchQueue(
        label: SteerConstants.appBundleIdentifier + ".ne-core",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func callC<T: Encodable>(
        _ request: T,
        _ fn: (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    ) throws -> Data {
        let payload = try JSONEncoder().encode(request)
        let jsonString = String(decoding: payload, as: UTF8.self)
        return jsonString.withCString { cStr in
            let outPtr = fn(cStr)!
            defer { SteerNE_Free(outPtr) }
            return Data(String(cString: outPtr).utf8)
        }
    }

    public static func invokeData(_ request: NEOperationRequest) throws -> Data {
        try callC(request, SteerNE_Invoke)
    }

    public static func invokeAsync(_ request: NEOperationRequest) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            cgoQueue.async {
                continuation.resume(with: Result { try invokeData(request) })
            }
        }
    }

    public static func tunnelStartData(_ request: NETunnelStartRequest) throws -> Data {
        try callC(request, SteerNE_TunnelStart)
    }

    public static func tunnelStopData() -> Data {
        let outPtr = SteerNE_TunnelStop()!
        defer { SteerNE_Free(outPtr) }
        return Data(String(cString: outPtr).utf8)
    }

    public static func tunnelControlData(_ request: NEOperationRequest) throws -> Data {
        try callC(request, SteerNE_TunnelControl)
    }

    public static func updateDefaultInterface(name: String, index: Int) {
        name.withCString { cStr in
            SteerNE_TunnelUpdateInterface(cStr, Int32(index))
        }
    }
}
