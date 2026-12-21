# ADR 0004：macOS 迁移至 NEPacketTunnelProvider App Extension 与内嵌 sing-box 静态核心

## 状态

系统扩展和分发方式已由 [Homebrew 发布方案](../../macos/DISTRIBUTION.md) 更新。以下为历史决策（取代 [ADR 0002](0002-macos-launchd-tun.md)）。

## 背景

ADR 0002 采用 root `LaunchDaemon + 外部 sing-box + SCDynamicStore` 以绕开付费 Apple Developer Program 门槛，但带来了三项固有痛点：

1. 需要以 root 常驻三个守护服务并在 `/usr/local/libexec/steer` 与 `/Library/LaunchDaemons` 写入特权组件；
2. 必须自行维护 `SCDynamicStore` / `networksetup` 的系统 DNS 接管、轮询与崩溃恢复；
3. 系统状态栏、系统设置 VPN 面板及第三方 VPN 共存缺少 macOS 原生生命周期感知。

在具备付费 Apple Developer Team（`LAZVVSZ5H6`）的前提下，macOS 原生 `NEPacketTunnelProvider` 可由系统内核统一管理虚拟 `utun` 网卡、路由表与 `NEDNSSettings` 的挂载与瞬时回收。

## 决定

1. **采用 App Extension（`.appex`，`packet-tunnel-provider`）而非 System Extension（`.systemextension`）**：
   - `Steer.app`（`com.bovmelo.steer`）与 `SteerTunnel.appex`（`com.bovmelo.steer.packet-tunnel`）均在当前登录用户上下文运行，天然共享 `~/Library/Group Containers/group.com.bovmelo.steer` 文件系统容器与 `flock` 文件锁，无需强制将应用移动到 `/Applications` 或通过 root XPC 跨用户同步配置与订阅存储。
   - **分发权衡（Apple TN3134）**：macOS 仅允许使用 `Apple Development`（已登记设备 UDID 的本机运行与 DMG 分发）或 `Apple Distribution`（App Store / TestFlight）激活 `.appex` 形态的 `packet-tunnel-provider`，不允许使用 `Developer ID Application` 公开直发 `.appex`。本分支定位于开发者自有 Team 与已登记设备使用，`package-ne-dmg.sh` 显式拦截 `Developer ID Application` 证书，且 `release.yml` 在缺少 Apple 签名 Secrets 时自动跳过 DMG 产物以避免发布无法激活的 ad-hoc 包。
2. **静态嵌入 `sing-box 1.14.4` 与 `cronet-go`（`libsteerne.a`）**：
   - `SteerTunnel.appex` 运行于 App Sandbox 内，不能 `fork/exec` 外部 `sing-box` 二进制。通过 `go build -buildmode=c-archive` 编译 `go/cmd/steer-ne` 并用 `libtool -static` 合并 `libcronet.a`，在进程内直接驱动 `sing-box`（含 `with_gvisor`、`with_quic`、`with_wireguard`、`with_utls`、`with_clash_api`、`with_naive_outbound`）。
   - `NEPlatformInterface.OpenInterface` 对系统分配的 `utun` fd 执行 `syscall.Dup`，保证内嵌 `sing-box` 实例在配置热重载或 WireGuard Endpoint 刷新重建时不会关闭 `NEPacketTunnelProvider` 持有的主 `utun` 描述符。
3. **热点认证（Captive Portal）与 AirDrop / Bonjour 保护**：
   - `NETunnelProviderProtocol` 保持 `includeAllNetworks = false`、`enforceRoutes = false`，并显式开启 `excludeLocalNetworks = true`；
   - `NEPacketTunnelNetworkSettings` 设置 MTU `4064`，并在内核 `excludedRoutes` 中排除回环、链路本地（`169.254.0.0/16`、`fe80::/10`）、组播（`224.0.0.0/4`、`ff00::/8`）及私网/CGNAT/ULA（按启用的 WireGuard `AllowedIPs` 精确挖除私网/ULA，但永不移除回环、链路本地与组播）；
   - `NWPathMonitor` 严格过滤 `awdl0`、`llw0`、`p2p*`、`anpi*`、`utun*`；
   - 运行时在内存中为 `captive.apple.com`、`netcts.cdn-apple.com` 注入物理网卡 Scoped DHCP DNS（`type: local`）无缓存解析与直连规则，并在用户规则之后追加 `.local`（及无 WireGuard 时的 `.lan` / `.home.arpa`）兜底直通，不修改磁盘 `sing-box.json` 以保持 `RuntimeDigest` 一致性。
4. **保持共享核心与 OpenWrt / Linux 零侵入**：
   - `go/internal/{intent,compiler,apply,generation,subscription,probe,uispec}` 与 OpenWrt / Linux 代码不做破坏性改动。
