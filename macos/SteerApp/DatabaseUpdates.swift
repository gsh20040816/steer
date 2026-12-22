// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if canImport(SteerShared)
import SteerShared
#endif
import Network
import SwiftUI

enum DatabaseKind: String, CaseIterable {
    case geo, nro

    var title: String { self == .geo ? "GeoSite / GeoIP" : "NRO 注册地数据库" }

    var defaultSource: String {
        SteerConstants.setting(self == .geo ? "SteerGeoSource" : "SteerNROSource")
    }
    var sourceKey: String { "database.\(rawValue).source" }
    var automaticKey: String { "database.\(rawValue).automatic" }
    func source() throws -> URL {
        try UpdateSource.url(UserDefaults.standard.string(forKey: sourceKey), fallback: defaultSource)
    }

    var intervalKey: String { "database.\(rawValue).intervalDays" }
    var retryKey: String { "database.\(rawValue).lastAttempt" }
}

enum UpdateSource {
    static func url(_ override: String?, fallback: String) throws -> URL {
        let value = (override ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value.isEmpty ? fallback : value),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else {
            throw BackendClientError.processFailed("请配置有效的 HTTPS 更新地址，不能包含用户名、密码或片段。")
        }
        return url
    }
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
        if defaults.object(forKey: kind.automaticKey) as? Bool == false { return false }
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
    @AppStorage private var automatic: Bool
    @AppStorage private var source: String
    @AppStorage private var interval: Int

    init(kind: DatabaseKind) {
        self.kind = kind
        _automatic = AppStorage(wrappedValue: true, kind.automaticKey)
        _source = AppStorage(wrappedValue: "", kind.sourceKey)
        _interval = AppStorage(wrappedValue: 7, kind.intervalKey)
    }


    var body: some View {
        let busy = updates.updating.contains(kind)
        let info = updates.installed[kind]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(kind.title, systemImage: kind == .geo ? "globe" : "map")
                    .font(.headline)
                if kind == .geo {
                    Label("本地规则已启用", systemImage: "lock.fill")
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
                Toggle("自动更新", isOn: $automatic).toggleStyle(.switch).controlSize(.small)
                Stepper("每 \(interval) 天", value: $interval, in: 1...90)
                    .fixedSize().disabled(!automatic)
                    .help("可设置 1 到 90 天。Steer 运行时检查，退出期间到期的更新在下次打开时执行。")
            }
            TextField("更新地址", text: $source, prompt: Text(kind.defaultSource))
                .textFieldStyle(.roundedBorder)
            Text(kind == .geo
                 ? "使用 HTTPS 规则包（tar.zst），留空恢复默认。关闭自动更新后继续使用本地规则；新规则在重新应用后生效。"
                 : "使用 HTTPS NRO 统计文件，留空恢复默认，离线时使用本机缓存。仅在本机查询 IP。")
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
        .onChange(of: automatic) { _ in updates.checkSchedule() }
    }
}

struct IPSettingsView: View {
    @AppStorage("showIPRegionFlags") private var enabled = false
    @AppStorage("resolveNodeRegions") private var resolve = false
    @AppStorage("homebrew.automatic") private var autoCheck = true
    @AppStorage("homebrew.source") private var checkSource = ""

    var body: some View {
        Form {
            Section {
                Toggle("显示 IP 国家或地区旗帜", isOn: $enabled)
                Toggle("自动解析节点域名并缓存地区", isOn: $resolve).disabled(!enabled)
            } header: {
                Text("IP 标注")
            } footer: {
                Text("旗帜表示估算使用地，与注册地不同时标注「广播 IP」。仅同时开启两项时，通过引导 DNS 解析节点列表中的域名，遇到虚拟地址时可用同一服务器显式指定直连的 HTTPS DNS 重试。地区在本机查询并缓存，断网时沿用上次结果。关闭旗帜可停止自动解析。")
            }
            Section { DatabaseSubscriptionView(kind: .nro) }
            Section("应用更新") {
                Toggle("自动检查 Homebrew 更新", isOn: $autoCheck)
                TextField("检查地址", text: $checkSource, prompt: Text(SteerCask.defaultSource))
                Text("仅支持 HTTPS Cask 文件，留空恢复默认。此处不改变安装使用的 Tap 和签名身份。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("立即检查") { HomebrewUpdates.shared.check(manual: true) }
            }
        }
        .formStyle(.grouped)
    }
}
