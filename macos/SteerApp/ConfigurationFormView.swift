// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct ConfigurationFormView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Picker("日志级别", selection: stringBinding("main", "log_level", required: true)) {
                    if model.draftValue(in: "main", key: "log_level")?.stringValue == nil {
                        Text("缺失（需修复）").foregroundStyle(.red).tag("")
                    }
                    ForEach(SteerUISpec.contract.logLevels) { option in
                        Text(option.label).tag(option.value)
                    }
                }
            } header: {
                Text("运行与日志")
            }

            Section {
                Picker("协议", selection: stringBinding("bootstrap", "protocol", required: true)) {
                    if model.draftValue(in: "bootstrap", key: "protocol")?.stringValue == nil {
                        Text("缺失（需修复）").foregroundStyle(.red).tag("")
                    }
                    ForEach(SteerUISpec.contract.bootstrapProtocols) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                TextField("服务器 IP", text: stringBinding("bootstrap", "server", required: true), prompt: Text("1.1.1.1"))
                TextField("端口", value: intBinding("bootstrap", "server_port"), format: .number)
                Picker("地址策略", selection: stringBinding("bootstrap", "strategy", required: true)) {
                    if model.draftValue(in: "bootstrap", key: "strategy")?.stringValue == nil {
                        Text("缺失（需修复）").foregroundStyle(.red).tag("")
                    }
                    ForEach(SteerUISpec.contract.bootstrapStrategies) { option in
                        Text(option.displayLabel).tag(option.value)
                    }
                }
            } header: {
                Text("Bootstrap DNS")
            } footer: {
                Text("请填写 IP 地址（如 223.5.5.5 或 1.1.1.1）。")
            }

            Section {
                TextField(
                    "缓存容量",
                    value: optionalIntBinding("main", "dns_cache_capacity"),
                    format: .number,
                    prompt: Text("4096（默认）")
                )
                Toggle("持久化 DNS 缓存", isOn: boolBinding("main", "dns_cache_persist"))
                Toggle("乐观缓存", isOn: boolBinding("main", "dns_optimistic_cache"))
            } header: {
                Text("DNS 缓存")
            } footer: {
                Text("留空使用默认容量。")
            }

            Section {
                TextField("直连探测", text: stringBinding("main", "probe_direct", required: true), prompt: Text("https://www.example.com/"))
                TextField("代理探测", text: stringBinding("main", "probe_proxy", required: true), prompt: Text("https://www.google.com/generate_204"))
                TextField("代理测速", text: stringBinding("main", "speedtest_proxy", required: true), prompt: Text("https://speed.example.com/file"))
            } header: {
                Text("连通性探测")
            } footer: {
                Text("仅支持 HTTPS 地址。")
            }

            Section {
                TextField(
                    "默认出站接口",
                    text: stringBinding("main", "default_interface"),
                    prompt: Text("留空自动检测（如 en0）")
                )
                MultilineStringListEditor(
                    label: "基础服务直连域名",
                    text: stringListBinding("main", "infra_domains"),
                    example: "ntp.aliyun.com"
                )
            } header: {
                Text("出站接口与直连域名")
            } footer: {
                Text("接口留空自动检测；直连域名强制绕过代理。")
            }
        }
        .formStyle(.grouped)
        .disabled(!model.canEditDraft)
    }

    private func stringBinding(
        _ section: String,
        _ key: String,
        required: Bool = false
    ) -> Binding<String> {
        Binding(
            get: {
                model.draftValue(in: section, key: key)?.stringValue ?? ""
            },
            set: { value in
                let current = model.draftValue(in: section, key: key)?.stringValue ?? ""
                guard value != current else { return }
                model.setDraftValue(
                    in: section,
                    key: key,
                    value: value.isEmpty && !required ? nil : .string(value)
                )
            }
        )
    }

    private func boolBinding(_ section: String, _ key: String) -> Binding<Bool> {
        Binding(
            get: { model.draftValue(in: section, key: key)?.boolValue ?? false },
            set: { value in
                let current = model.draftValue(in: section, key: key)?.boolValue ?? false
                guard value != current else { return }
                model.setDraftValue(in: section, key: key, value: .bool(value))
            }
        )
    }

    private func intBinding(_ section: String, _ key: String) -> Binding<Int> {
        Binding(
            get: { Int(model.draftValue(in: section, key: key)?.numberValue ?? 0) },
            set: { value in
                let current = Int(model.draftValue(in: section, key: key)?.numberValue ?? 0)
                guard value != current else { return }
                model.setDraftValue(
                    in: section,
                    key: key,
                    value: value == 0 ? nil : .number(Double(value))
                )
            }
        )
    }

    private func optionalIntBinding(_ section: String, _ key: String) -> Binding<Int?> {
        Binding(
            get: {
                guard let value = model.draftValue(in: section, key: key)?.numberValue,
                      value != 0 else { return nil }
                return Int(value)
            },
            set: { value in
                let rawCurrent = model.draftValue(in: section, key: key)?.numberValue
                let current: Int? = (rawCurrent != nil && rawCurrent != 0) ? Int(rawCurrent!) : nil
                let normalized = (value == 0) ? nil : value
                guard normalized != current else { return }
                if let normalized {
                    model.setDraftValue(in: section, key: key, value: .number(Double(normalized)))
                } else {
                    model.setDraftValue(in: section, key: key, value: nil)
                }
            }
        )
    }

    private func stringListBinding(_ section: String, _ key: String) -> Binding<String> {
        Binding(
            get: {
                let values = model.draftValue(in: section, key: key)?.arrayValue?.compactMap(\.stringValue) ?? []
                return DraftStringListCodec.text(from: values)
            },
            set: { raw in
                let currentValues = model.draftValue(in: section, key: key)?.arrayValue?.compactMap(\.stringValue) ?? []
                let values = DraftStringListCodec.values(from: raw)
                guard values != currentValues else { return }
                model.setDraftValue(
                    in: section,
                    key: key,
                    value: values.isEmpty ? nil : .array(values.map(JSONValue.string))
                )
            }
        )
    }
}
