# macOS (NEPacketTunnelProvider)

本仓库的 macOS 端采用原生 **Apple Network Extension（`NEPacketTunnelProvider` System Extension）+ 内嵌 Go `sing-box 1.14.4` 静态核心（`libsteerne.a`）** 架构，不再安装 root `LaunchDaemon`、外部 `sing-box` 进程或改写物理网卡的系统 DNS，同时完整保留 OpenWrt 与 Linux 平台适配器不变。

```text
Steer.app (APP_BUNDLE_ID)
  ├── SwiftUI 界面 + MenuBarExtra + NEBackendClient
  ├── 进程内静态链接 libsteerne.a（配置校验、保存、订阅手动更新、进程内临时实例节点/路由测速、Geo 清单、旧版配置导入）
  ├── App Group 共享容器：APP_GROUP_ID
  │     ├── config/config.json（权威 Saved Intent，schema 10）
  │     ├── state/（subscription-nodes、subscriptions、测速记录、sing-box cache.db）
  │     ├── run/（generations、current.json、pending-candidate.json、last-apply.json、logs/tunnel.log）
  │     └── geodata-seed/（保存完整 Geo 规则包，保留更新的本地版本）
  └── NETunnelProviderManager / NETunnelProviderSession (sendProviderMessage)
             ↓
TUNNEL_BUNDLE_ID.systemextension (TUNNEL_BUNDLE_ID, App Sandbox + NEPacketTunnelProvider)
  ├── 连接后按主程序请求下载订阅，复用运行中的路由和 DNS
  ├── setTunnelNetworkSettings（下发 IPv4/IPv6 路由、LAN 排除网段、WireGuard 网段与默认 NEDNSSettings；链路本地/组播/回环由系统按接口直连）
  ├── NWPathMonitor 跟踪真实物理 WAN 网卡（排除 awdl0/llw0/utun*，实时同步到 Go DefaultInterfaceMonitor）
  └── 内嵌 sing-box 1.14.4（dup 接管 utun fd、端口 53 DNS 劫持、热点探测 DHCP DNS 直通、WireGuard Endpoint 刷新、Clash API 遥测与两阶段事务化热重载）
```

## 来源

「来源 → 添加来源」可填写 HTTP(S) 订阅链接或选择本地文件，默认只同步节点。支持分享链接列表、Base64、sing-box JSON 和 Mihomo YAML / JSON。Mihomo 仅读取 `proxies` 中的节点，不下载 `proxy-providers`、不应用策略组、DNS 或规则。仅在使用完整 sing-box 策略时勾选「设为唯一规则来源」。

链接可设置下载出口和更新间隔。文件仅手动同步，每次读取原文件（UTF-8，最大 16 MiB）。文件书签只存在当前 Mac 的应用偏好设置中，迁移到另一台 Mac 后须重新选择文件。读取失败或无有效节点时保留上次成功导入的节点。

## 常用出口与配置详情

在「分流与出口」点组名下的图钉，或在「概览 → 常用出口 → 添加」选择要固定的组。按组右侧的「…」可排序或移除。固定顺序仅保存在本机，不会保存配置或发起连接。点组名回到分流图。未固定时，概览列出前 3 个可选组。固定后，概览展示已固定的组与尚未生效的预选。取消固定保留预选。如果组从配置中移除，概览会提示找不到该组，不会按同名自动换绑其他订阅。

- **预选出口** 在断开时，从「概览」或「分流与出口」点选具体出口或自动选优。标有「下次连接」的选择会在启动时优先于历史选择。可以改选或点「取消预选」恢复原先的记忆逻辑。点选配置默认项也会明确预选该项。未保存的编辑、状态切换或配置更新期间暂停预选。
- **生效范围** 预选独立保存在此 Mac 的共享目录，不改订阅、工作副本、JSON 默认值或当前网络。启动时核对组、来源和成员，已失效的选择会跳过。启动成功后清除预选记录，已选出口按内核原有机制记忆。启动失败时保留预选。测速、预览和热重载都不会消耗预选。

从概览底部或「内核配置 → 配置详情」进入。

- **配置预览** 根据工作副本与本地订阅节点生成 sing-box JSON，包含 macOS 补充的规则。不会下载、解析 WireGuard 对端、绑定端口、保存或应用。
- **本次加载** 只从已连接的扩展读取当前实例成功启动时的输入。按「刷新」读取新快照。临时切换的出口和自动选优结果看「分流与出口」。两个 JSON 页面均可分段查看或复制。凭据等字段已遮罩，域名、IP 及拓扑仍需保密，复制结果不适合直接运行。
- **来源** 同时显示各订阅自动应用范围、现有规则归属及更新来源。可按类型筛选，粘贴出口标签可查找组和节点，分别看其来源。未保存修改按上次加载或保存的工作副本对比，显示对象和字段名，不记录历史。
- **工作副本** 保留原始 JSON 编辑器，含未遮罩的敏感信息。修改后按原有保存和应用流程处理。

## 分流与出口

左边按规则顺序判断，未命中继续向下，命中向右走到出口。点击规则可预览路径，展开箭头可查看匹配条件和来源。点击中间的出口组可查看哪些规则共用它。实际连接可在「活跃连接」查看，能确认出口时可直接跳回分流图。

- **切换出口**　连接后点右侧选项，等待运行中的服务确认。切换影响同组的新连接。断开时点选出口可提前设置下次连接。多节点组支持自动选优，也可按配置单独选择 UDP 出口。
- **查看合并条件**　同一订阅、同一 DNS 配置、同一出口的简单规则可以合并成一张卡片。跨过其他 WireGuard 规则时须能证明目标网段互不相交。展开卡片可查看各条原规则及序号，从「编辑原规则」选择要修改的条目。图上的分组不改写订阅或执行顺序。
- **测连接与测下载**　连续点击右侧两列即可排队，切页后继续。连接测试最多同时跑 4 项，下载逐项进行并消耗流量。同一项重复点击只测一次。断开时可单测已保存的代理节点。连接后通过运行中的出口测延迟，保留手选出口，自动选优可能根据新结果切换节点。点「停止批量节点测速」会跳过批量队列里的剩余节点，单独点选的任务保留。
- **测 WireGuard**　只复用已连接的隧道，不会为测速再启动同一身份。点齿轮设置隧道内的 HTTPS 目标。测连接使用收到响应头的时间，下载需要无跳转、无需登录的文件直链，至少 64 KiB，每次最多读取 4 MiB。请勿使用订阅链接或带令牌的地址。未设置下载地址时整组下载跳过该隧道。目标不通不能单独证明隧道离线。
- **DNS**　侧栏「DNS」集中管理解析配置、引导服务器、地址策略和缓存。静态映射页按来源显示订阅中的域名及地址，只读，可搜索。「内核配置 → 常规」保留日志、测速地址、默认出站接口和基础服务直连域名。
- **维护配置**　「规则设置」可编辑分流规则和规则集，并可跳转到 DNS 与测速地址设置。「管理出口」包含出口与分组、节点库和 WireGuard。修改配置后保存并应用。「来源」单独管理节点来源、规则来源和订阅下载出口。

## DNS 分流图

在侧栏进入「DNS → 分流图」。左侧按工作副本生成的最终规则排序。选中一条后，右侧列出解析组、查询出口和业务出口，底部可展开对应的脱敏 JSON。静态映射的 A 和 AAAA 相邻应答会合并展示。需要增加域名时点「编辑规则」，需要增加解析器时点「管理服务器」。

- **选择出口**　默认跟随业务，服务器 `query_route`（含订阅 detour）可覆盖，本地解析组优先于服务器设置。已有显式直连不变。没有按供应商隐式重试。跟随业务时，DNS 使用该规则的主出口。可单独指定直连、代理组、WireGuard 或多节点组中的一个节点。如果业务组另配了 UDP 池，DNS 仍跟随主出口。切换已有出口组会影响共用该组的流量。断开时可预选下次使用的出口。只想改 DNS 时请使用「DNS 查询出口」选择独立路径。
- **添加上游**　手动模式只查首选。主备模式依次尝试，收到 NOERROR 或 NXDOMAIN 时停止。最快合格应答模式并发查询，优先采用首个 NOERROR，无此结果再接受 NXDOMAIN。整组失败返回 SERVFAIL。并行策略衡量的是 DNS 应答速度。内网域名只应交给可信内网解析器。
- **控制缓存**　图上方可修改全局缓存和引导 DNS。每组可继承、只读写未过期结果或关闭缓存，也可覆盖 TTL、超时和 A / AAAA 策略。解析器自身的域名用直连引导服务器解析。切换出口后，内核按网络环境和实际出口区分缓存。
- **核对结果**　从「诊断域名」选中具体域名。断开时默认只推演工作副本。连接后可观察内核的查询耗时、返回地址、TTL 及已记录的上游尝试。未观察到外发查询可能是缓存命中。启用系统对照会额外交给 macOS 解析。
- **保存**　解析组按原 DNS 配置与业务出口的组合保存在本地工作副本的 `main.dns_groups` 中。同一路径的规则共同使用设置。更改后请保存并应用。点「恢复原设置」可移除本地覆盖。如果订阅移除了引用的服务器或出口，请先修复引用或移除相关覆盖。旧版客户端无法识别带有该字段的配置，降级前应先移除覆盖并保存。

## 目录结构

- `Steer.xcodeproj`：Xcode 工程（含 `Steer` 主应用与 `SteerTunnel` System Extension 两个 Target，由 `scripts/generate-xcodeproj.py` 确定性生成）；
- `SteerApp/`：SwiftUI 界面、`NEBackendClient`、`SteerApp.entitlements` 与 `Assets.xcassets`；
- `SteerTunnel/`：`PacketTunnelProvider.swift`、`Info.plist` 与 `SteerTunnel.entitlements`（App Sandbox）；
- `SteerShared/`：主应用与扩展共享的常量、App Group 路径解析与 `CSteerNE` CGO 桥接层；
- `SteerAppTests/`：Swift 单元测试（含 `NEBackendClientTests` 与旧版配置导入回归测试）；
- `scripts/build-ne-core.sh`：增量检测 Go 源码变更，自动下载并合并 `../go/cmd/steer-ne` 与 `cronet-go`（NaiveProxy）为 `Build/SteerNECore/libsteerne.a` + `libsteerne.h` + `module.modulemap`；
- `scripts/generate-xcodeproj.py`：生成 `Steer.xcodeproj` 与 `AppIcon.appiconset`；
- `scripts/build-ne-app.sh`：一键编译 Go 静态核心、可选拉取最新 Geo SRS 数据并调用 `xcodebuild` 构建 `Steer.app`；
- `scripts/package-ne-zip.sh` 生成签名并公证的 Steer.app ZIP，详细步骤见 [Homebrew 发布说明](DISTRIBUTION.md)。
- `../go/internal/necore/`：内嵌 `sing-box` 运行时、`adapter.PlatformInterface` 实现、两阶段热重载回滚、有界日志轮转、进程内临时实例测速与控制面接口；
- `../go/internal/platform/macos/ne_plan.go`：面向 `NEPacketTunnelNetworkSettings` 的路由、DNS、WireGuard 挖除与 MTU（`4064`）确定性映射。

## Bundle ID、Team 与签名约定

| 项目 | 默认值 |
|---|---|
| Apple Developer Team | `APPLE_TEAM_ID` |
| 主应用 Bundle ID | `APP_BUNDLE_ID` |
| 隧道扩展 Bundle ID | `TUNNEL_BUNDLE_ID` |
| App Group | `APP_GROUP_ID` |
| Network Extension 权限 | `com.apple.developer.networking.networkextension` 开发版使用 `packet-tunnel-provider`，Developer ID 使用 `packet-tunnel-provider-systemextension` |
| 内嵌 sing-box 编译特性 | `with_gvisor`, `with_quic`, `with_wireguard`, `with_utls`, `with_clash_api`, `with_naive_outbound` |

### 开发和迁移

系统扩展位于 `Contents/Library/SystemExtensions/TUNNEL_BUNDLE_ID.systemextension`，包标识由构建变量指定，升级须沿用已有身份。开发构建使用 Xcode 自动签名，主程序需启用 System Extension 安装权限。正式构建使用单独的 [Developer ID 描述文件和签名流程](DISTRIBUTION.md)。在应用目录运行签名构建，首次连接时授权。断开正在使用的 Steer VPN 后再构建或替换应用。

配置、节点和 Geo 数据保留在登录用户的 App Group。系统扩展在独立目录中重建候选配置。XPC 双向校验签名，配置通过一次性令牌交给隧道。订阅由主程序安排，在线下载使用隧道内的出口，回写前检查本机配置是否变化。冷启动尝试迁移不超过 16 MiB 的旧缓存。新会话从 Steer 界面或菜单栏发起，系统设置单独启动 VPN 无法提供配置令牌。

### 从旧版 LaunchDaemon（`<= v0.15.8`）升级

1. 首次启动新版 `Steer.app` 时，若 App Group 中尚无配置且当前登录的是本机管理员用户（可读 `/Library/Application Support/Steer/config/config.json`，`root:admin 0640`），会自动将旧版 `config.json` 导入 App Group 容器。旧版 `state/` 目录归 `root:wheel 0700` 所有，普通用户进程无权读取，迁移后在「来源」页点击一次更新即可重新拉取订阅节点；非管理员账号无法读取旧配置，将初始化默认空白配置。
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

# 4. 无签名编译验证完整 Xcode 工程（Steer.app + TUNNEL_BUNDLE_ID.systemextension）
cd ..
STEER_UNSIGNED_BUILD=1 ./macos/scripts/build-ne-app.sh
```

## 热点认证（Captive Portal）与 AirDrop / Continuity 兼容设计

1. **`NETunnelProviderProtocol` 协议层配置**：
   - `includeAllNetworks = false`、默认 `enforceRoutes = false`：保留 macOS `captiveagent`（CNA 热点登录弹窗助手）、DHCP 与伴随设备底层直通路；
   - 默认 `excludeLocalNetworks = true`；启用非直连私网目的 IP/CIDR 后改为 false、`enforceRoutes = true`，精确包含目标并裁剪排除列表。切换模式需要断开重连。
2. **内核路由表精确裁剪（`ne_plan.go`）**：
   - 将通配（`0.0.0.0/8`、`::/8`）、回环（`127.0.0.0/8`、`::1/128`）、链路本地（`169.254.0.0/16`、`fe80::/10`）以及组播/广播（`224.0.0.0/4`、`240.0.0.0/4`、`ff00::/8`）同时从 `includedRoutes` 与 `excludedRoutes` 中移除，既不进入隧道，也不会在 `enforceRoutes = true` 下被 NECP 强制绑定到 `en0`，保障 iPhone 镜像（`awdl0`）、AirDrop、Bonjour 与多网卡本地通信正常。
   - 将私网/CGNAT/ULA（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`fc00::/7`，涵盖常见酒店/校园网 Captive Portal 网关）放入 `NEPacketTunnelNetworkSettings` 的 `excludedRoutes`；若用户启用了显式非直连私网规则或 WireGuard 隧道，通过 `netipx.IPSetBuilder` 自动从私网排除列表中挖除对应目标与 `AllowedIPs`（包括 `0.0.0.0/0` 或 `::/0` 全隧道对私网/ULA 的覆盖），同时永不将回环、链路本地或组播写入隧道路由。
3. **物理出站接口监控严格排除 `awdl0` / `llw0`**：
   - `PacketTunnelProvider` 的 `NWPathMonitor` 与 Go `detectPrimaryPhysicalInterface` 只采纳 `.wifi` / `.wiredEthernet` / `.cellular` 物理 WAN 接口，显式排除 `awdl*`、`llw*`、`p2p*`、`anpi*`、`bridge*`、`utun*`，杜绝代理 Socket 误绑到 AirDrop 无线直连网卡。
4. **热点探测域名直通与本地后缀兜底**：
   - 隧道运行时在内存中为 `captive.apple.com`、`netcts.cdn-apple.com` 注入高优先级物理网卡 Scoped DHCP DNS（`sing-box` `type: local`）无缓存解析与 `direct` 出站规则；同时在所有用户规则**之后**（默认规则之前）为 `.local`（及未启用 WireGuard 时的 `.lan` / `.home.arpa`）追加本地 DHCP DNS 兜底直通，既不覆盖用户的自定义内网/WireGuard 规则，又避免未匹配本地后缀泄漏到远端代理。

## 连接与诊断

从侧栏进入「连接与诊断」，默认打开「活跃连接」。侧栏数字代表活跃连接数。可按来源应用、进程、地址或出口筛选，在连接详情点「诊断此域名」带入域名、协议和端口。带入时不会发送查询。切回「活跃连接」时保留筛选条件和仍存在的选中连接。

「活跃连接」「域名诊断」「分流与出口」「概览」「节点库」「DNS」和「WireGuard」均默认开启 **IP 旗帜** 与节点域名地区解析缓存（无需额外开关）。旗帜表示目标 IP 在本地 GeoIP 规则中的估算使用地；注册地与估算使用地均已知且不同时显示「广播 IP」，悬停旗帜或查看详情可核对两地。私网、保留地址和无法确定使用地的 IP 不显示旗帜。

「节点库」在节点名前显示服务器地区，不代表代理的出口地区。同时开启旗帜和「解析节点域名」后打开节点库时（两项默认关闭），当前分组的节点域名会通过已保存的引导 DNS 在后台解析，按引导地址策略取首个可定位的地址。若只收到虚拟地址（198.18.0.0/15）等不可定位结果，仅在同一 IP 已启用直连、校验证书的标准 HTTPS DNS 时重试。没有可用地址时不猜测地区。悬停可查看 IP、地区和解析时间。

节点地区在本机缓存 6 小时，使用域名摘要作为索引。查询失败时保留上次结果，5 分钟内不重复请求。关闭旗帜停止新的标注查询。不会为了旗帜解析连接目标、DNS 上游或 WireGuard 对端，也不会改写节点地址。

在「活跃连接」中可按地区名、地区代码或「广播 IP」筛选。即使 VPN 已断开，也可以输入完整 IPv4 或 IPv6 地址离线查询。查询只读取本机数据，不向外发送地址，不改变 DNS 或路由。GeoIP 估算可能滞后，尤其是 CDN 和任播地址。「广播 IP」按两地差异标注，不能据此确定机房位置或实际 BGP 路径。

「分流与出口 → 远程规则集」顶部的 GeoSite / GeoIP 本地规则常驻，自动更新可以关闭。点击「立即更新」可替换完整规则包，分类和旗帜会重新读取。更新会校验清单、规则文件及已启用规则引用的分类。内核不再独立下载内置分类；重新应用后生效。

「网络与设置 → IP 标注」可以切换旗帜并管理 [NRO 注册地数据](https://www.nro.net/about/rirs/statistics/)。Steer 从 RIPE 下载 [NRO 汇总记录](https://ftp.ripe.net/pub/stats/ripencc/nro-stats/latest/nro-delegated-stats)，提取地址段和国家或地区代码，合并相邻同地区段并压缩缓存。断网或更新失败时沿用本机数据。缓存不存在或损坏时使用内置快照。构建时可运行 `python3 macos/scripts/generate-ip-registration.py /path/to/nro-delegated-stats` 更新内置快照。

两处都能立即更新、查看版本和最近成功更新时间，默认每 7 天更新，可分别调整为 1 至 90 天。两者均可分别关闭自动更新并指定 HTTPS 地址。Homebrew 更新检查也可关闭或指定源。Steer 运行且有网络时自动检查，退出期间到期的更新在下次打开时检查。旧数据没有本机更新时间时按数据版本日期计算。

也可以直接切到「域名诊断」，输入完整域名，选择 TCP 或 UDP 和目标端口，按回车。连通性探测、运行状态和最近日志位于「网络与日志」。

- **工作副本**与配置预览共用 macOS 编译和平台规则。默认离线，使用本机 Geo 种子、有效的下次预选和配置默认值，不消耗预选。未取得 IP 或缺少远程规则集时，推演可能与实际不同。
- **本次加载**通过当前 VPN 扩展的 DNS 路由器并行查询 A 和 AAAA。可能命中缓存，不连接目标网站。内核切换或查询失败时不会自动改用系统 DNS。
- **同时查询系统 DNS**会显式把域名交给 macOS 当前解析器。在工作副本中用系统返回的 IP 分别推演。在连接模式下额外显示系统结果供对照，推演仍只用内核结果。
- **路径推演**假设流量进入 TUN 且域名可识别。展开规则详情可见最终 JSON 的路径，界面序号从 1 开始，JSON 数组从 0 开始。路径是按规则与查询时的选择计算的，不能证明上游收到了查询。
- **实际观测**仅列出域名、传输协议和端口都匹配的活跃连接。旧连接可能沿用先前的出口。没有观测时不按 IP 猜测。
