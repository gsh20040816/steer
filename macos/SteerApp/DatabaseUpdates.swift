// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Network
import SwiftUI

enum DatabaseKind: String, CaseIterable {
    case geo, nro

    var title: String { self == .geo ? "GeoSite / GeoIP" : "NRO 注册地数据库" }

    var source: URL {
        switch self {
        case .geo:
            return URL(string: "https://gsh20040816.github.io/steer/geodata/latest/steer-geodata.tar.zst")!
        case .nro:
            return URL(string: "https://ftp.ripe.net/pub/stats/ripencc/nro-stats/latest/nro-delegated-stats")!
        }
    }

    var intervalKey: String { "database.\(rawValue).intervalDays" }
    var retryKey: String { "database.\(rawValue).lastAttempt" }
}

struct DatabaseInfo: Decodable, Equatable {
    let version: String
    let updatedAt: Int64
    let geosite: Int
    let geoip: Int

    enum CodingKeys: String, CodingKey {
        case version, geosite, geoip
        case updatedAt = "updated_at"
    }

    var updated: Date? {
        updatedAt > 0 ? Date(timeIntervalSince1970: Double(updatedAt)) : nil
    }

    // A bundled snapshot has a publication date but has never been refreshed locally.
    var published: Date? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = version.count == 12 ? "yyyyMMddHHmm" : "yyyyMMdd"
        return parser.date(from: version)
    }
}

struct DatabaseSchedule {
    let defaults: UserDefaults
    static let nroAutoKey = "database.nro.automatic"

    func interval(_ kind: DatabaseKind) -> Int {
        let days = defaults.integer(forKey: kind.intervalKey)
        return (1...90).contains(days) ? days : 7
    }

    func isDue(_ kind: DatabaseKind, info: DatabaseInfo?, now: Date) -> Bool {
        if kind == .nro, defaults.object(forKey: Self.nroAutoKey) as? Bool == false { return false }
        if let lastTry = defaults.object(forKey: kind.retryKey) as? Date,
           (0..<3600).contains(now.timeIntervalSince(lastTry)) { return false }
        guard let date = info?.updated ?? info?.published else { return true }
        return now.timeIntervalSince(date) >= Double(interval(kind)) * 86400
    }
}

@MainActor
final class DatabaseUpdates: ObservableObject {
    static let shared = DatabaseUpdates()
    @Published private(set) var installed = [DatabaseKind: DatabaseInfo]()
    @Published private(set) var updating = Set<DatabaseKind>()
    @Published private(set) var errors = [DatabaseKind: String]()
    private let schedule = DatabaseSchedule(defaults: .standard)
    private let connectivity = NWPathMonitor()
    private var online = false
    private var started = false
    private var loaded = false
    private weak var model: AppModel?

    func start(model: AppModel) {
        self.model = model
        guard !started else { return }
        started = true
        connectivity.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.online = path.status == .satisfied
                self?.checkSchedule()
            }
        }
        connectivity.start(queue: DispatchQueue(label: "Steer.DatabaseConnectivity"))
        Task {
            for kind in DatabaseKind.allCases {
                do { installed[kind] = try await NEBackendClient().databaseStatus(kind) }
                catch { errors[kind] = error.localizedDescription }
            }
            loaded = true
            while !Task.isCancelled {
                checkSchedule()
                do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            }
        }
    }

    func checkSchedule() {
        guard loaded, online else { return }
        for kind in DatabaseKind.allCases where schedule.isDue(kind, info: installed[kind], now: Date()) {
            update(kind)
        }
    }

    func update(_ kind: DatabaseKind) {
        guard updating.insert(kind).inserted else { return }
        errors[kind] = nil
        schedule.defaults.set(Date(), forKey: kind.retryKey)
        Task {
            defer { updating.remove(kind) }
            do {
                let info = try await NEBackendClient().updateDatabase(kind)
                installed[kind] = info
                schedule.defaults.removeObject(forKey: kind.retryKey)
                schedule.defaults.set(UUID().uuidString, forKey: "ipDatabaseRevision")
                if kind == .geo { await model?.refreshGeoCatalogs() }
            } catch {
                errors[kind] = error.localizedDescription
            }
        }
    }
}

struct DatabaseSubscriptionView: View {
    let kind: DatabaseKind
    @ObservedObject private var updates = DatabaseUpdates.shared
    @AppStorage(DatabaseSchedule.nroAutoKey) private var nroAutomatic = true
    @AppStorage private var interval: Int

    init(kind: DatabaseKind) {
        self.kind = kind
        _interval = AppStorage(wrappedValue: 7, kind.intervalKey)
    }

    private var automatic: Bool { kind == .geo || nroAutomatic }

    var body: some View {
        let busy = updates.updating.contains(kind)
        let info = updates.installed[kind]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(kind.title, systemImage: kind == .geo ? "globe" : "map")
                    .font(.headline)
                if kind == .geo {
                    Label("固定开启", systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(busy ? "正在更新…" : "立即更新") { updates.update(kind) }
                    .disabled(busy)
            }
            if let info {
                if kind == .geo {
                    Text("GeoSite \(info.geosite) 个分类  ·  GeoIP \(info.geoip) 个分类")
                }
                HStack(spacing: 14) {
                    Text("数据版本 \(info.version)")
                    if let date = info.updated {
                        Text("最近更新 \(date.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        if let date = info.published {
                            Text("数据日期 \(date.formatted(date: .abbreviated, time: .omitted))")
                        }
                        Text(kind == .geo ? "已安装 · 旧版未记录更新时间" : "内置快照")
                    }
                }.font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else if !busy {
                Text(updates.errors[kind] == nil ? "正在读取本机数据…" : "本机暂无可用数据")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if kind == .nro {
                    Toggle("自动更新", isOn: $nroAutomatic).toggleStyle(.switch).controlSize(.small)
                } else {
                    Text("自动更新")
                }
                Stepper("每 \(interval) 天", value: $interval, in: 1...90)
                    .fixedSize().disabled(!automatic)
                    .help("可设置 1 到 90 天。Steer 运行时检查，退出期间到期的更新在下次打开时执行。")
            }
            Text(kind == .geo
                 ? "更新完整规则包和 IP 使用地数据。运行中的内核仍会按天更新已引用的规则。"
                 : "联网时从 RIPE 更新，离线时使用本机缓存。仅在本机查询 IP。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = updates.errors[kind] {
                Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(kind == .geo ? 12 : 0)
        .background {
            if kind == .geo {
                RoundedRectangle(cornerRadius: 9).fill(.quaternary.opacity(0.45))
            }
        }
        .onChange(of: interval) { _ in updates.checkSchedule() }
        .onChange(of: nroAutomatic) { _ in updates.checkSchedule() }
    }
}

struct IPSettingsView: View {
    @AppStorage("showIPRegionFlags") private var enabled = true

    var body: some View {
        Form {
            Section {
                Toggle("显示 IP 国家或地区旗帜", isOn: $enabled)
            } header: {
                Text("IP 标注")
            } footer: {
                Text("旗帜表示估算使用地，与注册地不同时标注「广播 IP」。打开节点库时，通过引导 DNS 解析节点域名，遇到虚拟地址时可用同一服务器已启用的 HTTPS DNS 重试。地区在本机查询并缓存，断网时沿用上次结果。关闭旗帜可停止自动解析。")
            }
            Section {
                DatabaseSubscriptionView(kind: .nro)
            }
        }
        .formStyle(.grouped)
    }
}
