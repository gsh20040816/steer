// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SystemExtensions
#if canImport(SteerShared)
import SteerShared
#endif

// OSSystemExtensionRequest.delegate is weak. Keep each request alive through
// approval, even if the initial UI operation has already returned to the user.
@MainActor
final class TunnelActivation: NSObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private static var pending: [ObjectIdentifier: TunnelActivation] = [:]
    private var continuation: CheckedContinuation<[OSSystemExtensionProperties], Error>?
    private static let id = SteerConstants.tunnelBundleIdentifier

    private static func submit(_ request: OSSystemExtensionRequest) async throws -> [OSSystemExtensionProperties] {
        try await withCheckedThrowingContinuation { continuation in
            let delegate = TunnelActivation()
            delegate.continuation = continuation
            pending[ObjectIdentifier(request)] = delegate
            request.delegate = delegate
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    static func activate() async throws {
        _ = try await submit(.activationRequest(forExtensionWithIdentifier: id, queue: .main))
    }

    static func deactivate() async throws {
        let installed = try await submit(.propertiesRequest(forExtensionWithIdentifier: id, queue: .main))
        if installed.contains(where: { !$0.isUninstalling }) {
            _ = try await submit(.deactivationRequest(forExtensionWithIdentifier: id, queue: .main))
        }
    }

    static func status() async -> SystemComponentFact {
        func fact(_ state: SystemComponentFact.State, _ detail: String) -> SystemComponentFact {
            SystemComponentFact(id: "system_extension", label: "系统网络扩展", path: id,
                                state: state, detail: detail, requiredForInstallation: false)
        }
        do {
            let properties = try await submit(.propertiesRequest(forExtensionWithIdentifier: id, queue: .main))
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            if properties.contains(where: { $0.isEnabled && !$0.isUninstalling && $0.bundleVersion == build }) {
                return fact(.ready, "已启用")
            }
            if properties.contains(where: { $0.isAwaitingUserApproval }) {
                return fact(.inactive, "请在系统设置中允许 Steer 网络扩展")
            }
            if properties.contains(where: { $0.isEnabled && !$0.isUninstalling }) {
                return fact(.outdated, "下次连接时更新系统扩展")
            }
            return fact(.inactive, "首次连接时请求授权")
        } catch { return fact(.invalid, error.localizedDescription) }
    }

    static nonisolated func allowsReplacement(current: String, incoming: String) -> Bool {
        incoming.compare(current, options: .numeric) != .orderedAscending
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        Self.allowsReplacement(current: existing.bundleVersion, incoming: ext.bundleVersion) ? .replace : .cancel
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        continuation?.resume(throwing: BackendClientError.processFailed("请在系统设置中允许 Steer 网络扩展，授权后再次连接"))
        continuation = nil
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        finish(request, .success(properties))
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        finish(request, result == .completed ? .success([]) :
            .failure(BackendClientError.processFailed("请重新启动 Mac 以完成系统扩展变更")))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) { finish(request, .failure(error)) }

    private func finish(_ request: OSSystemExtensionRequest, _ result: Result<[OSSystemExtensionProperties], Error>) {
        Self.pending.removeValue(forKey: ObjectIdentifier(request))
        continuation?.resume(with: result)
        continuation = nil
    }
}
