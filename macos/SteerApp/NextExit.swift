// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
#if canImport(SteerShared)
import SteerShared
#endif

/// Shared with necore/next_exits.go. Keep credentials, names and the draft
/// out of the sidecar. A route and its independent UDP pool have distinct keys.
struct NextExit: Codable, Identifiable, Equatable {
    let id: OverviewPin.Key
    let target: String
    let kind: String
    let source: String?
}

struct NextExitStore {
    let paths: NEStoragePaths
    let disconnected: () -> Bool

    var url: URL {
        URL(fileURLWithPath: paths.stateDirectory).appendingPathComponent("next-exits-v1.json")
    }

    func read() throws -> [NextExit] {
        do {
            let entries = try JSONDecoder().decode([NextExit].self, from: Data(contentsOf: url))
            guard Set(entries.map(\.id)).count == entries.count else { throw CocoaError(.fileReadCorruptFile) }
            return entries
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    // Same lock as TunnelManager.Start. Never block the UI behind startup.
    // Read under the lock so an old window can't resurrect consumed choices.
    func update(_ change: (inout [NextExit]) -> Void, reset: Bool = false) throws -> [NextExit] {
        let fm = FileManager.default
        try fm.createDirectory(atPath: paths.runDirectory, withIntermediateDirectories: true)
        let lock = URL(fileURLWithPath: paths.runDirectory).appendingPathComponent("operation.lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, disconnected() else { throw POSIXError(.EBUSY) }
        var entries = reset ? [] : try read()
        change(&entries)
        if entries.isEmpty {
            do { try fm.removeItem(at: url) } catch CocoaError.fileNoSuchFile { }
        } else {
            try fm.createDirectory(atPath: paths.stateDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        }
        return entries
    }
}

extension RoutingGraph.Group {
    func nextExit(for target: String) -> NextExit? {
        guard canPin, enabled, let choice = choices.first(where: { $0.id == target && $0.enabled }),
              let kind = choice.targetKind else { return nil }
        return NextExit(id: pinKey, target: target, kind: kind, source: choice.targetSource)
    }

    @MainActor
    func preselected(_ model: AppModel) -> String? {
        guard !model.isRunning, !model.isDirty, model.draftSyntaxError == nil,
              let entry = model.nextExits.first(where: { $0.id == pinKey }),
              nextExit(for: entry.target) == entry else { return nil }
        return entry.target
    }

    @MainActor
    func canChoose(_ model: AppModel, _ monitor: TelemetryMonitor) -> Bool {
        model.isRunning ? canSwitch(model, monitor) : canPin && enabled && model.canPreselect
    }

    // Bind the action to the mode shown when the menu opened. A connect or
    // disconnect while the menu is open must never change the action's meaning.
    @MainActor
    func pick(_ target: String, offline: Bool, model: AppModel, monitor: TelemetryMonitor) {
        if offline {
            guard let request = nextExit(for: target) else { return }
            model.preselect(request)
        } else {
            choose(target, model: model, monitor: monitor)
        }
    }
}
