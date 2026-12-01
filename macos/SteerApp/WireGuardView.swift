// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AppKit

struct WireGuardImportResult: Decodable, Sendable {
    let tunnel: JSONValue
    let dns: [String]?
    let warnings: [String]?
}

struct WireGuardPage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        DraftCollectionView(model: model, descriptor: .wireguard)
    }
}

struct WireGuardPeerStatusCard: View {
    @ObservedObject var model: AppModel

    private func tunnelTitle(for tunnelID: String) -> String? {
        model.draftItems(for: "wireguard_tunnels").first(where: { $0.identifier == tunnelID })?.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Endpoint 解析状态", systemImage: "network")
                    .font(.headline)
                Spacer()
                Text("\(model.runtime.wireguard.count) 项")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(model.runtime.wireguard.enumerated()), id: \.offset) { _, peer in
                HStack(spacing: 10) {
                    if let title = tunnelTitle(for: peer.tunnel) {
                        Text(title)
                            .fontWeight(.medium)
                            .lineLimit(1)
                    }
                    Text(peer.server)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("→")
                        .foregroundStyle(.tertiary)
                    Text(peer.address ?? "等待解析")
                        .font(.callout.monospaced())
                        .foregroundStyle(peer.address == nil ? .secondary : .primary)
                        .lineLimit(1)
                    if let error = peer.error, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }
            Text("以上为 Endpoint 解析状态，不代表握手成功。域名每 60 秒检查；地址变化会重载核心，现有连接可能中断。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.quaternary))
    }
}

struct WireGuardImportSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var document = ""
    @State private var name = "wg_direct"
    @State private var createRule = true
    @State private var preview: WireGuardImportResult?
    @State private var error = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导入 WireGuard")
                    .font(.title2.weight(.semibold))
                Text("粘贴 .conf 配置或选择文件。私钥仅写入配置，不显示在导入摘要中。")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()

            Form {
                Section("基本设置") {
                    TextField("隧道名称", text: $name)
                }

                if let preview {
                    Section("解析结果") {
                        LabeledContent(
                            "Peer 数量",
                            value: "\(preview.tunnel.objectValue?["peers"]?.arrayValue?.count ?? 0) 个"
                        )
                        if !prefixes(preview).isEmpty {
                            LabeledContent("AllowedIPs") {
                                Text(prefixes(preview).joined(separator: "\n"))
                                    .font(.callout.monospaced())
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                        }
                        if prefixes(preview).contains("0.0.0.0/0") || prefixes(preview).contains("::/0") {
                            Label("包含全网段：自动分流规则会接管其后的剩余流量。", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        ForEach(preview.warnings ?? [], id: \.self) { warning in
                            Label(warning, systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("分流与出口") {
                        Toggle("创建 AllowedIPs 分流规则（位于默认规则之前）", isOn: $createRule)
                        Text("将创建一条隧道和一个 WireGuard 出口。保存并应用后生效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section("WireGuard 配置 (.conf)") {
                        TextEditor(text: $document)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 240)
                        HStack {
                            Text("支持标准 WireGuard [Interface] 与 [Peer] 配置。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("选择 .conf 文件…") {
                                let panel = NSOpenPanel()
                                panel.allowsMultipleSelection = false
                                if panel.runModal() == .OK, let url = panel.url {
                                    do { document = try String(contentsOf: url, encoding: .utf8) }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 12) {
                if !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let preview {
                    Button("返回") { self.preview = nil }
                    Button("导入到工作副本") {
                        if model.importWireGuard(preview, name: name, createRule: createRule) {
                            dismiss()
                        } else {
                            error = createRule
                                ? "无法导入；请确保配置包含默认规则及 DNS Profile"
                                : "无法写入工作副本"
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(busy ? "正在解析…" : "解析并预览") {
                        busy = true
                        error = ""
                        Task {
                            do { preview = try await model.previewWireGuard(document) }
                            catch { self.error = error.localizedDescription }
                            busy = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 720, minHeight: 560)
    }

    private func prefixes(_ value: WireGuardImportResult) -> [String] {
        (value.tunnel.objectValue?["peers"]?.arrayValue ?? []).flatMap {
            ($0.objectValue?["allowed_ips"]?.arrayValue ?? []).compactMap(\.stringValue)
        }
    }
}

struct WireGuardDraftForm: View {
    @Binding var object: [String:JSONValue]
    var body: some View {
        Section("隧道") {
            Toggle("启用",isOn:boolBinding($object,"enabled"))
            TextField("名称",text:stringBinding($object,"name"))
            TextField("本机隧道地址（每行一个 /32 或 /128）",text:stringListBinding($object,"address"),axis:.vertical)
            SecureField("私钥",text:stringBinding($object,"private_key",required:true))
            Picker("Endpoint 地址策略",selection:stringBinding($object,"endpoint_strategy")) {
                Text("继承 Bootstrap").tag("")
                ForEach(SteerUISpec.contract.bootstrapStrategies) { option in Text(option.displayLabel).tag(option.value) }
            }
            TextField("监听 UDP 端口（0 自动）",value:intBinding($object,"listen_port"),format:.number)
            TextField("MTU（0 使用默认）",value:intBinding($object,"mtu"),format:.number)
        }
        ForEach(Array((object["peers"]?.arrayValue ?? []).indices),id:\.self) { index in
            Section("Peer \(index+1)") {
                WireGuardPeerForm(object:element("peers",index))
                Button("删除 Peer",role:.destructive) { remove("peers",index) }
            }
        }
        Section { Button("添加 Peer") { append("peers",["public_key":.string(""),"allowed_ips":.array([])]) } }
        Section("远端访问本机") {
            Text("只开放下列服务；其他 WG 入站一律拒绝。本机服务通常看到的是回环源地址。").font(.caption)
            ForEach(Array((object["access"]?.arrayValue ?? []).indices),id:\.self) { index in
                WireGuardAccessForm(object:element("access",index))
                Button("删除服务",role:.destructive) { remove("access",index) }
                Divider()
            }
            Button("开放本机服务") { append("access",["source_ip_cidr":.array([]),"network":.string("tcp"),"port":.number(22),"target":.string("127.0.0.1"),"target_port":.number(22)]) }
        }
    }
    private func element(_ key:String,_ index:Int) -> Binding<[String:JSONValue]> {
        Binding(get:{ let a=object[key]?.arrayValue ?? []; return a.indices.contains(index) ? a[index].objectValue ?? [:] : [:] },set:{ value in
            var a=object[key]?.arrayValue ?? []; guard a.indices.contains(index) else {return}; a[index] = .object(value); object[key] = .array(a)
        })
    }
    private func append(_ key:String,_ value:[String:JSONValue]) { var a=object[key]?.arrayValue ?? [];a.append(.object(value));object[key] = .array(a) }
    private func remove(_ key:String,_ index:Int) {var a=object[key]?.arrayValue ?? [];guard a.indices.contains(index) else{return};a.remove(at:index);object[key] = .array(a)}
}
private struct WireGuardPeerForm: View {
    @Binding var object:[String:JSONValue]
    var body: some View {
        TextField("公钥",text:stringBinding($object,"public_key",required:true))
        SecureField("预共享密钥（可选）",text:stringBinding($object,"pre_shared_key"))
        TextField("Endpoint 域名或 IP",text:stringBinding($object,"server"))
        TextField("Endpoint 端口",value:intBinding($object,"server_port"),format:.number)
        TextField("AllowedIPs（每行一个 CIDR）",text:stringListBinding($object,"allowed_ips"),axis:.vertical)
        TextField("Keepalive 秒数（0 关闭）",value:intBinding($object,"persistent_keepalive"),format:.number)
    }
}
private struct WireGuardAccessForm: View {
    @Binding var object:[String:JSONValue]
    var body: some View {
        TextField("允许的远端源地址（CIDR）",text:stringListBinding($object,"source_ip_cidr"),axis:.vertical)
        Picker("协议",selection:stringBinding($object,"network",required:true)) {Text("TCP").tag("tcp");Text("UDP").tag("udp")}
        TextField("WG 目标端口",value:intBinding($object,"port"),format:.number)
        TextField("本机回环地址",text:stringBinding($object,"target",required:true))
        TextField("本机服务端口",value:intBinding($object,"target_port"),format:.number)
    }
}
