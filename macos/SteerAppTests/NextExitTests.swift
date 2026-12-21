// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import SteerShared
@testable import SteerApp

@MainActor
final class NextExitTests: XCTestCase {
    private let raw = #"""
    {"nodes":[{"id":"a","name":"A"},{"id":"b","name":"B"}],
     "routes":[{"id":"d","kind":"direct"},{"id":"w","kind":"wireguard","name":"WG","tunnel":"t","source_subscription":"child"},
               {"id":"p","kind":"single","name":"Pool","nodes":["a","b"],"udp_nodes":["b","a"]},
               {"id":"mix","name":"Group","kind":"selector","source_subscription":"s","members":["d","w"]}],
     "rules":[{"id":"r","route":"mix","domain_match":["one.test"]},{"id":"f","default":true,"route":"p"}]}
    """#

    private func fixture(disconnected: @escaping () -> Bool = { true }) -> (AppModel, NextExitStore, TelemetryMonitor) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = NextExitStore(paths: .resolve(overrideRoot: root), disconnected: disconnected)
        let model = AppModel(backend: NEBackendClient(paths: store.paths), exitStore: store)
        model.rawJSON = raw
        let monitor = TelemetryMonitor(client: TelemetryBackendClient(
            fetchTelemetry: { XCTFail(); return TelemetrySnapshot(available: false) },
            closeConnection: { _ in XCTFail() }, selectProxy: { _, _ in XCTFail("offline intent sent to live backend") }))
        return (model, store, monitor)
    }

    func testNextExitPersistsReplacesCancelsWithoutChangingDraftOrConnecting() throws {
        let (model, store, monitor) = fixture()
        let group = try XCTUnwrap(model.routingGraph.groups.first { $0.title == "Group" })
        XCTAssertTrue(group.canChoose(model, monitor))
        XCTAssertNil(group.preselected(model))
        group.pick("steer-route-w", offline: true, model: model, monitor: monitor)
        let first = try XCTUnwrap(try store.read().first)
        XCTAssertEqual(first.kind, "wireguard")
        XCTAssertEqual(first.source, "child")
        XCTAssertEqual(first.id.subscription, "s")
        let reopened = AppModel(backend: NEBackendClient(paths: store.paths), exitStore: store)
        reopened.rawJSON = raw
        reopened.refreshNextExits()
        XCTAssertEqual(group.displayedChoice(reopened, monitor), "steer-route-w")
        group.pick("steer-route-d", offline: true, model: reopened, monitor: monitor)
        XCTAssertEqual(reopened.nextExits.count, 1)
        XCTAssertEqual(group.preselected(reopened), group.defaultTag)
        model.cancelPreselection(first)
        XCTAssertEqual(model.nextExits, reopened.nextExits)
        model.cancelPreselection(try XCTUnwrap(model.nextExits.first))
        XCTAssertNil(group.preselected(model))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.configPath))
        XCTAssertFalse(model.isDirty || model.isRunning || reopened.isDirty || reopened.isRunning)
        XCTAssertEqual(model.rawJSON, raw)
        XCTAssertTrue(monitor.pendingSelections.isEmpty)
    }

    func testIndependentAutomaticAndUDPChoicesAndConsumption() throws {
        let (model, store, monitor) = fixture()
        let primary = try XCTUnwrap(model.routingGraph.groups.first { $0.id == "steer-route-p" })
        let udp = try XCTUnwrap(model.routingGraph.groups.first { $0.id == "steer-route-p-udp" })
        primary.pick(primary.id + "-auto", offline: true, model: model, monitor: monitor)
        udp.pick(udp.id + "-node-a", offline: true, model: model, monitor: monitor)
        XCTAssertEqual(try store.read().map(\.kind), ["auto", "node"])
        XCTAssertEqual(try store.read().map(\.id.udp), [false, true])
        XCTAssertEqual(udp.preselected(model), "steer-route-p-udp-node-a")
        model.runtime.healthy = true
        XCTAssertNil(udp.preselected(model))
        XCTAssertNil(primary.displayedChoice(model, monitor))
        try FileManager.default.removeItem(at: store.url)
        model.refreshNextExits()
        XCTAssertTrue(model.nextExits.isEmpty)
        model.runtime.healthy = false
        XCTAssertNil(primary.preselected(model))
    }

    func testDraftStatusAndStaleMenuCannotCrossModesOrSubscriptions() throws {
        var disconnected = false
        let (model, store, monitor) = fixture { disconnected }
        let group = try XCTUnwrap(model.routingGraph.groups.first { $0.title == "Group" })
        func pick() { group.pick("steer-route-w", offline: true, model: model, monitor: monitor) }
        pick()
        disconnected = true
        model.isDirty = true
        pick()
        model.isDirty = false
        model.isBusy = true
        pick()
        model.isBusy = false
        model.runtime.healthy = true
        pick()
        model.runtime.healthy = false
        group.pick("steer-route-w", offline: false, model: model, monitor: monitor)
        group.pick("not-a-member", offline: true, model: model, monitor: monitor)
        model.rawJSON = raw.replacingOccurrences(of: "child", with: "replacement")
        pick()
        model.rawJSON = raw.replacingOccurrences(of: #""s""#, with: #""other""#)
        pick()
        XCTAssertTrue(try store.read().isEmpty)
        model.rawJSON = raw
        pick()
        model.rawJSON = raw.replacingOccurrences(of: "child", with: "replacement")
        let replacement = try XCTUnwrap(model.routingGraph.groups.first { $0.title == "Group" })
        XCTAssertNil(replacement.preselected(model))
        XCTAssertEqual(replacement.displayedChoice(model, monitor), replacement.defaultTag)
    }

    func testStartupLockAndCorruptFileDoNotSilentlyOverwrite() throws {
        let (model, store, monitor) = fixture()
        let group = try XCTUnwrap(model.routingGraph.groups.first { $0.title == "Group" })
        let lock = store.paths.runDirectory + "/operation.lock"
        try FileManager.default.createDirectory(atPath: store.paths.runDirectory, withIntermediateDirectories: true)
        let fd = open(lock, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        group.pick("steer-route-w", offline: true, model: model, monitor: monitor)
        close(fd)
        XCTAssertNotNil(model.nextExitError)
        XCTAssertTrue(try store.read().isEmpty)
        group.pick("steer-route-w", offline: true, model: model, monitor: monitor)
        XCTAssertNil(model.nextExitError)
        try Data("invalid".utf8).write(to: store.url)
        model.refreshNextExits()
        XCTAssertTrue(model.unreadableNextExits)
        XCTAssertFalse(model.canPreselect)
        model.clearUnreadablePreselections()
        XCTAssertTrue(model.canPreselect)
        XCTAssertTrue(try store.read().isEmpty)
    }
}
