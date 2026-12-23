// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
#if canImport(SteerShared)
import SteerShared
#endif

enum SteerCask {
    static var defaultSource: String {
        "https://raw.githubusercontent.com/\(SteerConstants.setting("SteerTapRepository"))/HEAD/Casks/steer.rb"
    }
    static let command = "/Applications/Steer.app/Contents/Resources/update-steer.command"
    // Read only the constrained format emitted by the release job. Never evaluate Ruby.
    static func version(_ data: Data, repository: String = SteerConstants.setting("SteerReleaseRepository")) throws -> String {
        guard data.count < 16384, let text = String(data: data, encoding: .utf8) else {
            throw BackendClientError.invalidResponse
        }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "cask \"steer\" do", lines.last == "end",
              let v = lines.first(where: { $0.hasPrefix("version ") }),
              v.range(of: #"^version "[0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8}"$"#, options: .regularExpression) != nil,
              lines.contains(where: { $0.range(of: #"^sha256 "[a-f0-9]{64}"$"#, options: .regularExpression) != nil }),
              lines.contains("app \"Steer.app\""),
              lines.contains("url \"https://github.com/\(repository)/releases/download/v#{version}/steer-macos-arm64.zip\"") else {
            throw BackendClientError.invalidResponse
        }
        return String(v.dropFirst(9).dropLast())
    }

    /// The full version of a prerelease build, or nil for stable and local builds.
    static func prerelease(_ version: String = SteerConstants.setting("SteerVersion")) -> String? {
        version.contains("-") ? version : nil
    }

    static func alphaCommand(tap: String = SteerConstants.setting("SteerTapRepository")) -> String {
        let token = tap.lowercased().replacingOccurrences(of: "/homebrew-", with: "/")
        return "brew update && brew upgrade --cask \(token)/steer@alpha"
    }

    static func newer(_ remote: String, than local: String) -> Bool {
        remote.compare(local, options: .numeric) == .orderedDescending
    }
}

@MainActor
final class HomebrewUpdates {
    static let shared = HomebrewUpdates()
    private var timer: Timer?
    private var checking = false
    private let last = "homebrew.lastSuccessfulCheck"

    func start() {
        guard timer == nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in Self.shared.check() }
        }
        check()
    }

    func check(manual: Bool = false) {
        guard !checking, manual || UserDefaults.standard.object(forKey: "homebrew.automatic") as? Bool != false else { return }
        guard !SteerConstants.setting("SteerTapRepository").isEmpty,
              !SteerConstants.setting("SteerReleaseRepository").isEmpty else {
            if manual { show("无法检查更新", "此构建没有配置 Homebrew 发布仓库。") }
            return
        }
        // The stable cask says nothing about newer previews; those update through Homebrew directly.
        if let version = SteerCask.prerelease() {
            if manual { showPrerelease(version) }
            return
        }
        if !manual, let previous = UserDefaults.standard.object(forKey: last) as? Date,
           Date().timeIntervalSince(previous) < 86400 { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let source = try UpdateSource.url(UserDefaults.standard.string(forKey: "homebrew.source"), fallback: SteerCask.defaultSource)
                let request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard response.url?.scheme == "https", response.url?.host == source.host, (response as? HTTPURLResponse)?.statusCode == 200 else { throw BackendClientError.invalidResponse }
                let version = try SteerCask.version(data)
                let local = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                UserDefaults.standard.set(Date(), forKey: last)
                guard !local.isEmpty && SteerCask.newer(version, than: local) else {
                    if manual { show("Homebrew 暂无更新", "当前版本 \(local)") }
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Steer \(version) 已在 Homebrew 上可用"
                alert.informativeText = "更新脚本将在终端中下载并校验新版本，然后断开 Steer VPN 并退出。网络可能短暂中断。安装后将重新打开 Steer，保留所有配置。"
                alert.addButton(withTitle: "通过 Homebrew 更新")
                alert.addButton(withTitle: "复制更新命令")
                alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    do { try launchScript() }
                    catch { show("无法打开更新脚本", error.localizedDescription) }
                case .alertSecondButtonReturn:
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SteerCask.command, forType: .string)
                default: break
                }
            } catch {
                if manual { show("无法检查或启动 Homebrew 更新", error.localizedDescription) }
            }
        }
    }

    private func launchScript() throws {
        guard let source = Bundle.main.url(forResource: "update-steer", withExtension: "command"),
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw CocoaError(.fileNoSuchFile)
        }
        // Keep the executing script outside the app that Homebrew will replace.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Steer-\(UUID().uuidString).command")
        try FileManager.default.copyItem(at: source, to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.path)
        NSWorkspace.shared.open([copy], withApplicationAt: terminal, configuration: .init()) { _, error in
            if let error { Task { @MainActor in self.show("无法打开终端", error.localizedDescription) } }
        }
    }

    private func showPrerelease(_ version: String) {
        let alert = NSAlert()
        alert.messageText = "当前为预览版 \(version)"
        alert.informativeText = "预览版不支持应用内更新。请先断开 VPN 并退出 Steer，再在终端运行：\n\n\(SteerCask.alphaCommand())"
        alert.addButton(withTitle: "复制更新命令")
        alert.addButton(withTitle: "关闭").keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(SteerCask.alphaCommand(), forType: .string)
        }
    }

    private func show(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
