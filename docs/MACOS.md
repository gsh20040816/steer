# macOS

macOS 版采用 **Apple Network Extension（`NEPacketTunnelProvider` System Extension）+ 进程内静态链接 `libsteerne.a`（Go 核心 + `sing-box 1.14.4`）** 架构：

- **SwiftUI 图形界面与菜单栏（`Steer.app`）**：和 OpenWrt 的 LuCI、Linux 的网页界面共用同一套 `internal/uispec` 界面契约，通过 `NEBackendClient` 直接调用进程内链接的 `libsteerne.a` 完成配置校验、保存、订阅管理、进程内临时实例测速与 Geo 规则查询，并通过 `NETunnelProviderManager` / `NETunnelProviderSession` 管理隧道生命周期。
- **数据面扩展（`com.bovmelo.steer.packet-tunnel.systemextension`）**：运行在系统 App Sandbox 中的 `NEPacketTunnelProvider`，负责向 macOS 内核下发 `NEPacketTunnelNetworkSettings`（路由、排除网段、MTU `4064` 与作为系统默认解析器的 `NEDNSSettings`），跟踪物理 WAN 网卡变化，并在进程内运行内嵌 `sing-box 1.14.4`。

```text
Steer.app (com.bovmelo.steer)
  ├── 编辑配置（Draft）
  ├── 进程内调用 libsteerne.a：读取 / 校验 / 保存 / 节点与路由测速 / 订阅更新（免管理员密码）
  ├── App Group 共享容器：~/Library/Group Containers/group.com.bovmelo.steer/Library/Application Support/Steer/
  │     ├── config/config.json
  │     ├── state/（subscription-nodes、subscriptions、测速结果、cache.db）
  │     ├── run/（generations、current.json、pending-candidate.json、last-apply.json、logs/tunnel.log）
  │     └── geodata-seed/（自动同步 App Bundle 内置 SRS 规则集）
  └── NETunnelProviderManager / sendProviderMessage
             ↓
com.bovmelo.steer.packet-tunnel.systemextension (com.bovmelo.steer.packet-tunnel, NEPacketTunnelProvider)
  ├── setTunnelNetworkSettings → 系统 utun 路由表 + 作为默认解析器的 NEDNSSettings
  ├── NWPathMonitor → 跟踪真实 Wi-Fi / 以太网 / 蜂窝物理网卡（排除 awdl0/llw0）
  └── 内嵌 sing-box 1.14.4（dup 接管 utun fd、端口 53 DNS 劫持、热点探测 DHCP DNS 直通、WireGuard 刷新、Clash API 遥测与两阶段事务化热重载）
```

具体签名边界（Apple TN3134）、Xcode 调试与 GitHub Actions Secrets 配置步骤参见 [`macos/README.md`](../macos/README.md)。

## 三份配置：Draft、Saved、Active

界面里会反复出现这三个词：

- **Draft**：界面里正在编辑、还没保存的配置。
- **Saved**：已经写入 App Group 共享容器 `config/config.json` 的配置。这是唯一的权威配置。
- **Active**：`com.bovmelo.steer.packet-tunnel.systemextension` 内嵌 `sing-box` 当前实际在运行的配置。扩展在独立目录重新编译，通过签名校验的 XPC 交换配置，成功后主程序记录对应的本地版本。

## 图形界面与生命周期

各页面保持与三端统一的职责：

- **总览**：显示 Draft/Saved/Active 三者是否一致、当前 Draft 里六类对象各有多少、校验错误和警告、最近一次应用的结果，以及常用操作。
- **基础设置**：编辑全局选项、测试网址、DNS 缓存和引导 DNS。
- **节点、路由、DNS、规则、订阅、WireGuard、本地代理**：用表格和表单编辑，支持拖动排序与导入/导出。
- **实时遥测**：隧道连接期间通过带超时的 `NETunnelProviderSession.sendProviderMessage` 查询扩展进程内回环 Clash API 的实时连接、流量速率与策略组延迟测试。
- **高级（JSON）**：直接编辑完整 Canonical Intent JSON。
- **诊断**：显示校验结果、最近一次应用、网络测试和结果摘要、DNS 接管检查，以及按需加载的有界轮转运行日志（`run/logs/tunnel.log`，单文件上限 512 KiB，自动轮转为 `tunnel.log.1`）。
- **系统**：列出 `com.bovmelo.steer.packet-tunnel.systemextension` 扩展状态、App Group 容器、Geo 规则数据清单、系统 VPN Profile 状态与内嵌 `sing-box` 编译特性（`with_gvisor`、`with_quic`、`with_wireguard`、`with_utls`、`with_clash_api`、`with_naive_outbound`），并在检测到旧版 LaunchDaemon 时提供一键迁移清理。保留的用户配置文件不计入“已安装系统组件”，默认卸载系统 VPN 配置后保留用户数据且不会误报残留组件。

工具栏和菜单栏按钮语义：

- **保存**：在跨进程文件锁（`run/operation.lock`）保护下校验并把 Draft 原子写入 Saved。只读查询（`status`、`state`、`diff` 等）和长耗时网络测速不持有排他锁，不会阻塞界面交互。
- **应用已保存**：从磁盘读取 Saved，通过内嵌 `sing-box` 原生配置检查生成候选 generation。若隧道未启动则暂存候选配置并启动 VPN（仅在扩展成功启动 `sing-box` 后才将 `current.json` 切换到新配置并清理旧 generation；若启动超时或失败则停止连接并保留上一可用 generation）；若隧道已连接则通过 `sendProviderMessage` 执行两阶段事务化热重载：外层 VPN `utun` 会话不断开，运行配置未变化（`Unchanged`）时不重启核心，运行配置变化时先更新 `setTunnelNetworkSettings` 再重建内嵌 `sing-box` 实例（现有活动连接会中断；若新实例启动失败则自动恢复上一运行实例与路由）。
- **保存并应用**：先保存再应用。
- **启用开关**：只修改 Saved 里的 `enabled` 并立即启停隧道，不动 Draft。若保存 `enabled=true` 后原生检查失败，界面仍会同步更新最新的 Saved revision，避免后续保存冲突；停用时会等待系统 VPN 会话确认进入 `.disconnected` 后再清理运行态快照。

### 未保存修改保护与并发冲突处理

- **未保存修改保护**：应用启动后只自动读取一次配置，关闭主窗口从菜单栏重新打开不会丢失内存中的 Draft。执行重新读取、安装/修复组件或退出应用时，若 Draft 有未保存修改，会弹出「保存 / 丢弃 / 取消」确认；后台 VPN 状态变化通知在 Draft 处于未保存编辑态时不会覆盖草稿。
- **Revision 冲突三选项**：每次读取记下 SHA-256（revision），保存和应用在文件锁内比对当前 Saved 的 revision。若不一致则返回 `REVISION_CONFLICT`，界面提供「重新读取 Saved / 保留本地 Draft / 强制覆盖」（强制覆盖携带最新 revision 再次原子比对，不跳过并发保护）。
- **订阅与测速**：订阅节点存储在 App Group 的 `state/subscription-nodes/<订阅 ID>.json` 中，不写入 `config.json` 也不抢占 revision。应用运行且隧道已连接时，每 5 分钟自动检查到期（`AutomaticUpdateDue`）的启用订阅并静默刷新节点存储（不隐式触发 Apply）。节点与单节点路由测速在应用进程内启动绑定到物理 WAN 网卡的临时 `sing-box` 回环 Mixed 监听器完成测量。

## DNS、热点认证（Captive Portal）与 AirDrop 保护

在 Network Extension 模式下，不再通过 `networksetup` 或 `scutil` 改写物理网卡的系统 DNS：系统在隧道连接期间通过作为系统默认解析器的 `NEDNSSettings`（`198.18.0.2` / `fdfe:dcba:9876::2`，`matchDomains: [""]`）路由 DNS，隧道断开或进程退出时由 macOS 内核自动还原。

进入 `utun` 的端口 53 TCP/UDP 查询由 `sing-box` 的 `hijack-dns` 接管。同时针对 macOS 系统生态做了四层保护：

1. **`NETunnelProviderProtocol` 协议配置**：设置 `includeAllNetworks = false`、`excludeLocalNetworks = true`、`enforceRoutes = false`，保留 `captiveagent` 热点登录弹窗助手、DHCP、Bonjour/mDNS 与直连局域网。
2. **内核 `excludedRoutes` 精确裁剪**：回环、链路本地（`169.254.0.0/16`、`fe80::/10`）、组播（`224.0.0.0/4`、`ff00::/8`）及私网/CGNAT/ULA 默认排除在隧道之外；启用 WireGuard 时自动从私网/ULA 排除列表中挖除 `AllowedIPs`（含 `0.0.0.0/0` 与 `::/0` 全隧道），同时始终保留回环、链路本地与组播排除以保障 AirDrop 与 Bonjour。
3. **物理网卡过滤**：`NWPathMonitor` 与 Go 默认网卡探测器严格过滤掉 `awdl0`、`llw0`、`p2p*`、`anpi*`、`utun*`，防止代理连接误绑到 AirDrop 专用接口。
4. **热点探测域名直通与本地后缀兜底**：运行时在内存中为 `captive.apple.com`、`netcts.cdn-apple.com` 注入高优先级物理网卡 Scoped DHCP DNS（`type: local`）无缓存解析与 `direct` 出站；并在所有用户规则**之后**为 `.local`（及未启用 WireGuard 时的 `.lan` / `.home.arpa`）追加本地 DHCP DNS 直通兜底，不覆盖用户的 WireGuard 或内网自定义规则。

## 相对旧版 LaunchDaemon（`<= 0.15.8`）的行为变化与升级说明

- **升级与数据导入**：管理员用户首次启动新版且 App Group 尚无配置时，会自动导入 `/Library/Application Support/Steer/config/config.json`（`root:admin 0640`）；旧版 `state/` 目录为 `root:wheel 0700`，普通用户进程无法读取，升级后需在「订阅」页点一次更新以重新拉取订阅节点。非管理员账号无法读取旧配置，将生成默认配置。若检测到旧版 LaunchDaemon plist 仍存在，导入时会将 `enabled` 置为 `false` 并在「系统」页提示一键清理旧服务。
- **重启后行为**：未配置 VPN On-Demand 规则，macOS 重启或注销重登后隧道不会自动在后台自启，需在菜单栏、应用内或系统设置 VPN 中开启。
- **私网分流与 MTU**：未启用覆盖对应网段的 WireGuard `AllowedIPs` 时，RFC1918/CGNAT/ULA 私网目标在内核路由表即被排除出隧道，直走物理网卡（因此针对私网 IP 的分流规则仅在启用了覆盖该网段的 WireGuard 隧道或经本地代理入口进入时才经过 `sing-box`）。隧道 MTU 从旧版 `9000` 调整为适配 Darwin NE 页大小余量的 `4064`。

## 故障排查

- **提示“Network Extension 隧道未连接”**：打开 macOS「系统设置 → VPN」确认 `Steer` 配置存在且处于启用状态；若为源码自行构建，请确认 Xcode 中两个 Target 均使用了含 `Packet Tunnel` 与 `App Groups` 能力的有效 Provisioning Profile。
- **查看运行日志** 在 Steer 已连接时打开「诊断」，读取扩展提供的近期日志。

## 不支持的功能

- 按来源 MAC 匹配（`source_mac_address`）。
- Linux nftables IPv6 内核直连（`bypass` / `direct_bypass`）。
- Tor 节点：扩展运行在 macOS App Sandbox 中无法启动外部 `tor` 进程，且内嵌静态核心不含 embedded Tor（自定义 `executable_path`、`extra_args`、`data_directory` 亦由平台校验直接拒绝）。
- Linux 的 `auto_redirect`、nftables，以及 macOS 的 pf。
- 识别应用自身写死的 DoH/DoQ 加密 DNS 查询。
