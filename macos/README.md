# macOS (NEPacketTunnelProvider)

本仓库的 macOS 端采用原生 **Apple Network Extension（`NEPacketTunnelProvider` App Extension）+ 内嵌 Go `sing-box 1.14.4` 静态核心（`libsteerne.a`）** 架构，不再安装 root `LaunchDaemon`、外部 `sing-box` 进程或改写物理网卡的系统 DNS，同时完整保留 OpenWrt 与 Linux 平台适配器不变。

```text
Steer.app (com.bovmelo.steer)
  ├── SwiftUI 界面 + MenuBarExtra + NEBackendClient
  ├── 进程内静态链接 libsteerne.a（配置校验、保存、订阅定时/手动更新、进程内临时实例节点/路由测速、Geo 清单、旧版配置导入）
  ├── App Group 共享容器：group.com.bovmelo.steer
  │     ├── config/config.json（权威 Saved Intent，schema 10）
  │     ├── state/（subscription-nodes、subscriptions、测速记录、sing-box cache.db）
  │     ├── run/（generations、current.json、pending-candidate.json、last-apply.json、logs/tunnel.log）
  │     └── geodata-seed/（自动按 manifest 原子同步 App Bundle 内置 SRS 规则集）
  └── NETunnelProviderManager / NETunnelProviderSession (sendProviderMessage)
             ↓
SteerTunnel.appex (com.bovmelo.steer.packet-tunnel, App Sandbox + NEPacketTunnelProvider)
  ├── setTunnelNetworkSettings（下发 IPv4/IPv6 路由、LAN/AirDrop/组播排除网段、WireGuard 网段与默认 NEDNSSettings）
  ├── NWPathMonitor 跟踪真实物理 WAN 网卡（排除 awdl0/llw0/utun*，实时同步到 Go DefaultInterfaceMonitor）
  └── 内嵌 sing-box 1.14.4（dup 接管 utun fd、端口 53 DNS 劫持、热点探测 DHCP DNS 直通、WireGuard Endpoint 刷新、Clash API 遥测与两阶段事务化热重载）
```

## 目录结构

- `Steer.xcodeproj`：Xcode 工程（含 `Steer` 主应用与 `SteerTunnel` App Extension 两个 Target，由 `scripts/generate-xcodeproj.py` 确定性生成）；
- `SteerApp/`：SwiftUI 界面、`NEBackendClient`、`SteerApp.entitlements` 与 `Assets.xcassets`；
- `SteerTunnel/`：`PacketTunnelProvider.swift`、`Info.plist` 与 `SteerTunnel.entitlements`（App Sandbox）；
- `SteerShared/`：主应用与扩展共享的常量、App Group 路径解析与 `CSteerNE` CGO 桥接层；
- `SteerAppTests/`：Swift 单元测试（含 `NEBackendClientTests` 与旧版配置导入回归测试）；
- `scripts/build-ne-core.sh`：增量检测 Go 源码变更，自动下载并合并 `../go/cmd/steer-ne` 与 `cronet-go`（NaiveProxy）为 `Build/SteerNECore/libsteerne.a` + `libsteerne.h` + `module.modulemap`；
- `scripts/generate-xcodeproj.py`：生成 `Steer.xcodeproj` 与 `AppIcon.appiconset`；
- `scripts/build-ne-app.sh`：一键编译 Go 静态核心、可选拉取最新 Geo SRS 数据并调用 `xcodebuild` 构建 `Steer.app`；
- `scripts/package-ne-dmg.sh`：构建 Release 版 `Steer.app`、嵌入旧版卸载器与第三方开源许可证、执行 `Apple Development` 证书 + Provisioning Profile 签名并打包 `steer-macos-arm64.dmg`；
- `../go/internal/necore/`：内嵌 `sing-box` 运行时、`adapter.PlatformInterface` 实现、两阶段热重载回滚、有界日志轮转、进程内临时实例测速与控制面接口；
- `../go/internal/platform/macos/ne_plan.go`：面向 `NEPacketTunnelNetworkSettings` 的路由、DNS、WireGuard 挖除与 MTU（`4064`）确定性映射。

## Bundle ID、Team 与签名约定

| 项目 | 默认值 |
|---|---|
| Apple Developer Team | `LAZVVSZ5H6` |
| 主应用 Bundle ID | `com.bovmelo.steer` |
| 隧道扩展 Bundle ID | `com.bovmelo.steer.packet-tunnel` |
| App Group | `group.com.bovmelo.steer` |
| Network Extension 权限 | `com.apple.developer.networking.networkextension` = `packet-tunnel-provider` |
| 内嵌 sing-box 编译特性 | `with_gvisor`, `with_quic`, `with_wireguard`, `with_utls`, `with_clash_api`, `with_naive_outbound` |

> **关于 Apple TN3134（App Extension 分发边界）的重要说明**：
> - 本工程使用 **App Extension（`.appex` + `packet-tunnel-provider`）**，主应用与扩展以同一登录用户身份共享 `~/Library/Group Containers/group.com.bovmelo.steer` 容器。
> - 根据 Apple Technical Note TN3134，macOS 上的 `.appex` Packet Tunnel 支持 **`Apple Development` 签名**（供 Xcode 本机运行，或通过 `package-ne-dmg.sh` 打包 DMG 分发给 Provisioning Profile 中已登记 UDID 的自用/团队 Mac）；**不支持** `Developer ID Application` 证书（面向任意未登记设备公开直发 Developer ID 公证 DMG 需改用 `OSSystemExtensionRequest` + `.systemextension` 形态；Mac App Store / TestFlight `.pkg` 上架流尚未在本脚本中实现）。`scripts/package-ne-dmg.sh` 会自动拦截误传的 `Developer ID Application` 证书。

### 用自己的 Apple Developer Team 构建

若其他开发者希望使用自己的付费 Apple Developer 账号在源码上构建，只需同步修改以下标识符后执行 `python3 macos/scripts/generate-xcodeproj.py` 重新生成工程：

1. `macos/SteerShared/SteerConstants.swift`：`teamIdentifier`、`appBundleIdentifier`、`tunnelBundleIdentifier`、`appGroupIdentifier`；
2. `macos/SteerApp/SteerApp.entitlements` 与 `macos/SteerTunnel/SteerTunnel.entitlements`：`com.apple.security.application-groups`；
3. `macos/scripts/generate-xcodeproj.py`：`DEVELOPMENT_TEAM` / `DevelopmentTeam` 与 `PRODUCT_BUNDLE_IDENTIFIER`；
4. `macos/scripts/package-ne-dmg.sh`：`app_identifier` / `tun_identifier` 的默认回退值（有描述文件时脚本会自动从描述文件的 `Entitlements` 中提取）。

### 在 Xcode 中签名运行

1. 构建或直接打开工程（`SteerTunnel` Target 的 Build Phase 每次构建都会自动增量检查 `../go` 源码并按需重编 `libsteerne.a`）：
   ```sh
   # 可选：预先拉取最新 Geo SRS 规则集并无签名验证编译
   STEER_FETCH_GEODATA=1 STEER_UNSIGNED_BUILD=1 ./macos/scripts/build-ne-app.sh
   open macos/Steer.xcodeproj
   ```
2. 在 Xcode **Settings → Accounts** 登录对应的付费 Apple Developer 账号，确保 `Steer` 与 `SteerTunnel` 两个 Target 的 **Signing & Capabilities** 自动生成包含 **Network Extensions (`Packet Tunnel`)** 与 **App Groups (`group.com.bovmelo.steer`)** 的 Provisioning Profile，随后直接点击 **Run**。
3. 首次在应用「系统」页点击 **安装系统组件**（或直接启用配置），系统会弹出原生的 **“允许 Steer 添加 VPN 配置”** 提示，确认后即可在系统设置与菜单栏中免管理员密码启停与热重载隧道。

### 从旧版 LaunchDaemon（`<= v0.15.8`）升级

1. 首次启动新版 `Steer.app` 时，若 App Group 中尚无配置且当前登录的是本机管理员用户（可读 `/Library/Application Support/Steer/config/config.json`，`root:admin 0640`），会自动将旧版 `config.json` 导入 App Group 容器。旧版 `state/` 目录归 `root:wheel 0700` 所有，普通用户进程无权读取，迁移后在「订阅」页点击一次更新即可重新拉取订阅节点；非管理员账号无法读取旧配置，将初始化默认空白配置。
2. 若系统仍残留旧版 `/Library/LaunchDaemons/com.steer.steer*.plist` 服务：
   - 导入时会自动将 `main.enabled` 置为 `false`，并在应用前阻止启动 NE 隧道，防止新旧双 `utun` 抢路由；
   - 「系统」页面会将「旧版 LaunchDaemon 守护服务」标记为待更新，点击 **安装 / 更新组件**（或 **卸载组件**）即可一次性请求管理员权限停止并清理旧版 LaunchDaemon，同时保留已导入的配置。

## 命令行构建与测试

> 注意：运行 `swift test` 前必须先执行一次 `./macos/scripts/build-ne-core.sh` 生成 `macos/Build/SteerNECore/libsteerne.a`。

```sh
# 1. 构建 Go 内嵌静态核心（含 Cronet / NaiveProxy）
./macos/scripts/build-ne-core.sh

# 2. 运行 Go 测试（无 tag 默认套件 + 完整 NE tag 套件）
cd go
go test -race ./internal/necore/... ./internal/platform/macos/...
go test -tags "with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_naive_outbound,badlinkname,tfogo_checklinkname0" \
  -ldflags "-checklinkname=0" ./internal/necore/...

# 3. 运行 Swift 单元测试（链接 libsteerne.a）
cd ../macos
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --disable-sandbox

# 4. 无签名编译验证完整 Xcode 工程（Steer.app + SteerTunnel.appex）
cd ..
STEER_UNSIGNED_BUILD=1 ./macos/scripts/build-ne-app.sh
```

## 热点认证（Captive Portal）与 AirDrop / Continuity 兼容设计

1. **`NETunnelProviderProtocol` 协议层配置**：
   - `includeAllNetworks = false`、`enforceRoutes = false`：保留 macOS `captiveagent`（CNA 热点登录弹窗助手）、DHCP 与伴随设备底层直通路；
   - `excludeLocalNetworks = true`（macOS SDK 默认值为 `NO`，已显式设为 `YES`）：直连局域网、Bonjour/mDNS、AirPlay 保留在物理网卡。（注：`excludeAPNs` / `excludeCellularServices` / `excludeDeviceCommunication` 仅在 `includeAllNetworks = true` 时生效，此处不作无效堆砌。）
2. **内核路由表 `excludedRoutes` 精确裁剪（`ne_plan.go`）**：
   - 将回环、链路本地（`169.254.0.0/16`、`fe80::/10`）、组播（`224.0.0.0/4`、`ff00::/8`）以及私网/CGNAT/ULA（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`fc00::/7`，涵盖常见酒店/校园网 Captive Portal 网关）直接放入 `NEPacketTunnelNetworkSettings` 的 `excludedRoutes`。
   - 若用户启用了 WireGuard 隧道，通过 `netipx.IPSetBuilder` 自动从私网排除列表中挖除 `AllowedIPs`（包括 `0.0.0.0/0` 或 `::/0` 全隧道对私网/ULA 的覆盖），同时始终保留回环、链路本地（`fe80::/10`）与组播排除，确保 WireGuard 全隧道下 AirDrop 与 Bonjour 依旧正常。
3. **物理出站接口监控严格排除 `awdl0` / `llw0`**：
   - `PacketTunnelProvider` 的 `NWPathMonitor` 与 Go `detectPrimaryPhysicalInterface` 只采纳 `.wifi` / `.wiredEthernet` / `.cellular` 物理 WAN 接口，显式排除 `awdl*`、`llw*`、`p2p*`、`anpi*`、`bridge*`、`utun*`，杜绝代理 Socket 误绑到 AirDrop 无线直连网卡。
4. **热点探测域名直通与本地后缀兜底**：
   - 隧道运行时在内存中为 `captive.apple.com`、`netcts.cdn-apple.com` 注入高优先级物理网卡 Scoped DHCP DNS（`sing-box` `type: local`）无缓存解析与 `direct` 出站规则；同时在所有用户规则**之后**（默认规则之前）为 `.local`（及未启用 WireGuard 时的 `.lan` / `.home.arpa`）追加本地 DHCP DNS 兜底直通，既不覆盖用户的自定义内网/WireGuard 规则，又避免未匹配本地后缀泄漏到远端代理。

## GitHub Actions 自动打包与签名配置

- **CI（`.github/workflows/ci.yml`）**：无需配置任何 Apple 证书 Secret。每次推送/PR 在 Linux 上运行无 tag 的 `go test -race ./...`，在 macOS arm64 Runner 上编译 `libsteerne.a`、运行完整 NE tag 的 Go 测试与 Swift 测试，并以 `STEER_UNSIGNED_BUILD=1` 验证 `Steer.app` + `SteerTunnel.appex` 构建。
- **Release（`.github/workflows/release.yml` + `macos/scripts/package-ne-dmg.sh`）**：推送 `v*` tag 时，若仓库未配置 Apple 签名 Secrets，流水线会自动跳过 macOS DMG 产物（打印告警，不阻塞 OpenWrt 与 Linux 发版，也绝不发布无法激活 VPN 的 ad-hoc DMG）；配置以下 Secrets 后会自动签名并随 Release 发布 `steer-macos-arm64.dmg`：

| Secret 名称 | 是否必需 | 说明与获取方式 |
|---|---|---|
| `APPLE_CERTIFICATE_P12_BASE64` | **必需** | 钥匙串导出 **`Apple Development`** 证书（含私钥）为 `.p12`，执行 `base64 -i cert.p12 \| pbcopy` |
| `APPLE_CERTIFICATE_PASSWORD` | **必需** | 导出 `.p12` 时设置的密码 |
| `APPLE_APP_PROVISION_PROFILE_BASE64` | **必需** | Apple Developer 后台为 `com.bovmelo.steer`（开启 `Network Extensions` + `App Groups`，并勾选目标 Mac 设备 UDID）下载的 `.provisionprofile` 做 Base64 |
| `APPLE_TUNNEL_PROVISION_PROFILE_BASE64` | **必需** | Apple Developer 后台为 `com.bovmelo.steer.packet-tunnel`（开启 `Network Extensions` + `App Groups`，并勾选目标 Mac 设备 UDID）下载的 `.provisionprofile` 做 Base64 |
| `APPLE_TEAM_ID` | 可选 | 默认自动从 Provisioning Profile 提取（如 `LAZVVSZ5H6`） |
| `APPLE_CODESIGN_IDENTITY` | 可选 | 默认自动选用导入证书中的首个有效签名身份 |
