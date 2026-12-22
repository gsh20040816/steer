# 配置与使用

配置格式是 schema 10。每个平台只有一份配置，界面只编辑这一份：

- OpenWrt：`/etc/config/steer`（UCI），用 LuCI 编辑；
- Linux：`/etc/steer/config.json`（Canonical JSON），用网页界面编辑；
- macOS：`~/Library/Group Containers/APP_GROUP_ID/Library/Application Support/Steer/config/config.json`（Canonical JSON），用 App 编辑。

订阅节点不写在配置里，而是由订阅保存在订阅节点存储里（见[订阅](#订阅)），配置里只有手动节点。

下面的例子用 UCI 写法，JSON 里字段名相同。

## 基本配置

```uci
config steer 'main'
	option schema_version '10'
	option enabled '1'
	option log_level 'warn'
	option dns_cache_capacity '4096'
	option dns_cache_persist '1'
	option dns_optimistic_cache '1'
	option probe_direct 'https://www.baidu.com/'
	option probe_proxy 'https://www.google.com/generate_204'
	option speedtest_proxy 'https://speed.cloudflare.com/__down?bytes=1000000'

config bootstrap 'bootstrap'
	option protocol 'udp'
	option server '1.1.1.1'
	option server_port '53'
	option strategy 'prefer_ipv4'
```

三个测试网址都必须填，而且必须是 HTTPS，不能带用户名密码或 `#` 片段。没有默认值。

- `probe_direct`：直连测试的目标；
- `probe_proxy`：代理测试的目标，也是单独测试节点和路由时的默认目标；
- `speedtest_proxy`：下载测速的目标。

引导 DNS（Bootstrap）只支持 UDP/TCP，服务器必须写 IP。`strategy` 可选 `prefer_ipv4`、`prefer_ipv6`、`ipv4_only`、`ipv6_only`，节点可以用 `domain_strategy` 单独指定（见下面「节点域名的解析策略」）。引导 DNS 只用来解析节点服务器、DNS 服务器这类基础设施的域名；直连的 UDP/TCP 引导 DNS 会发出明文 53 查询，但里面没有用户访问的域名。

## 节点、路由和前置代理

规则指向路由，不直接指向节点。路由有三种：`direct`（直连）、`block`（拒绝）、`single`（走某个节点）。

```uci
config node 'front_node'
	option name 'Front'
	option type 'socks'
	option server '192.0.2.10'
	option server_port '1080'

config node 'exit_node'
	option name 'Exit'
	option type 'vless'
	option server 'proxy.example'
	option server_port '443'
	option uuid '00000000-0000-4000-8000-000000000001'
	option tls_server_name 'proxy.example'

config route 'direct'
	option kind 'direct'

config route 'front'
	option kind 'single'
	option node 'front_node'

config route 'exit'
	option kind 'single'
	option node 'exit_node'
	option detour 'front'

config route 'block'
	option kind 'block'
```

- `detour` 留空表示节点直接连接；填了就必须指向另一条启用的 single 路由。可以多层嵌套，但不能指向自己或绕成环。
- 直连和拒绝路由不能有 `detour`，也不能被当作别人的 `detour`。
- 拒绝路由为了兼容旧配置仍写作 `kind 'block'`，编译后是 sing-box 的 `action: reject`，不会生成已废弃的 block 出站。

支持的节点类型：`socks http shadowsocks vmess vless trojan hysteria shadowtls tuic hysteria2 anytls ssh naive tor`。具体字段看协议；未知字段、写错的字段和协议不支持的选项都会报错。三端都可以把节点导出成分享链接，格式和限制见[分享链接兼容性](SUBSCRIPTION_COMPATIBILITY.md)。

**节点域名的解析策略**

节点的服务器写域名时，默认按引导 DNS 的 `strategy` 解析。某个节点要用别的策略，就在节点上写 `domain_strategy`。比如全局是 `prefer_ipv6`，osa-01 走 IPv4 的延迟是 88 ms、走 IPv6 是 264 ms，就给它单独写 `prefer_ipv4`；IPv6 更快的 lax-01 不用写：

```uci
config node 'osa_01'
	option name 'osa-01'
	option type 'socks'
	option server 'osa.example'
	option server_port '1080'
	option domain_strategy 'prefer_ipv4'
```

- 可选 `prefer_ipv4`、`prefer_ipv6`、`ipv4_only`、`ipv6_only`，写错报 `INVALID_DOMAIN_STRATEGY`。不写就跟随引导 DNS 的 `strategy`，界面上叫「跟随默认」，字段名叫「域名解析策略」。
- 除 Tor 以外的节点类型都能写；Tor 没有服务器，写了报错。
- 只影响服务器是域名的节点：仍然用引导 DNS 解析，只是换成这个策略。服务器写 IP 的节点不需要解析，写了也不会改变运行配置。
- 节点用在带 `detour` 的路由里时：不写，节点域名交给前置代理去解析；写了，改为本机用引导 DNS 按这个策略解析，再经前置连接解析出的地址。
- 单独测试节点和路由时，也按这个策略解析。
- 分享链接里没有这个字段：导入的节点和订阅节点都不带它，导出时也不写进链接。订阅节点复制到我的节点后，可以再给副本设置。

## DNS 配置

`dns_profiles[].query_route` 可填一个启用的非 block 出口 ID（包括直连）。不填时，macOS 跟随对应业务主路由，其他平台沿用直连。订阅明确提供的 detour 保留。macOS 的 `main.dns_groups` 按服务器与业务路由组合覆盖该选择，空 exit 重新跟随业务。多上游必须显式配置 fallback 或 race，单个 DoH 地址失败不会自动换服务器。引导解析独立于业务查询。

macOS 在应用中单独管理 Geo 包、NRO 和版本检查地址及自动更新。手动定义的远程规则集沿用各自设置。

```uci
config dns_profile 'secure_dns'
	option protocol 'https'
	option server '1.1.1.1'
	option server_port '443'
	option tls_server_name 'one.one.one.one'
	option path '/dns-query'
```

- 协议支持 `udp tcp tls https quic h3`。
- macOS 未设置查询出口时，规则选了代理路由，DNS 查询也走同一条路由和它的整条前置链。
- 本地 SOCKS/HTTP/Mixed 入口收到域名时，会先用 sing-box 的 `resolve` 按同一套 DNS 规则解析，再做路由。所以直连不会用引导 DNS 解析业务域名，代理也用规则选中的 DNS 配置。目标已经是 IP 的不解析。
- Steer 不设置全局的 `dns.strategy`，客户端自己发的 A/AAAA 查询原样处理。DNS 服务器写的是域名时，用引导 DNS 的 `strategy` 解析它。sing-box 1.14 废弃了 DNS 规则里的 `strategy`，所以从 schema 9 起去掉了 `dns_profile.strategy`。
- 缓存容量、持久化和乐观缓存是全局设置。

**DNS 接管的范围**

- 各平台只接管进入各自接管路径的 TCP/UDP 53 端口查询。
- 应用自己发的 DoH、DoT、DoQ 是普通流量，53 端口接管认不出来，也改不了。所以界面和文档都不承诺「所有 DNS 都经过选定的 DNS 配置」。
- 诊断页的 DNS 检查只核对当前运行的配置里有没有预期的 sing-box/nftables 规则，不是抓包，不能证明没有泄漏。
- 为了网络稳定，Steer 不会把整个 TUN 或本地链路的流量都丢给 DNS 劫持。

**ping**

ICMP echo 按共享的三层规则处理，规则顺序和直连、WireGuard、拒绝都照常生效；命中普通代理路由的改走直连。Linux/OpenWrt 上来源地址可路由的交给内核转发，来源是本机 TUN 地址的由 sing-box 直连出口发出；macOS 全部经 TUN 转发。

## 远程规则集与规则

除了内置的 `geosite:` / `geoip:` 与手写域名/IP 条件，还可以订阅 sing-box 远程规则集（`.srs` 二进制或 `.json` 源码），在多条分流规则里复用：

```uci
config rule_set 'openai'
	option enabled '1'
	option name 'OpenAI'
	option format 'binary'
	option url 'https://example.com/ruleset/geosite-openai.srs'
	option detour 'exit'
	option update_interval '24h'
```

- `format`：支持 `binary`（`.srs`）和 `source`（`.json`）。
- `url`：必须是有效的 HTTP 或 HTTPS URL（不能含 `#` 片段）。
- `detour`：可选，指定下载与后台刷新该规则集时使用的路由（不能指向 `block` 拒绝路由；留空默认走直连）。
- `update_interval`：可选，后台定时刷新间隔（如 `24h`）。

规则严格按配置里的顺序匹配，命中第一条就停。最后必须有且只有一条启用的默认规则，默认规则后面不能再有启用的普通规则。

```uci
config rule 'service'
	option name 'Example service'
	option dns_profile 'secure_dns'
	option route 'exit'
	list rule_set 'openai'
	list domain_match 'domain:example.com'
	list domain_match 'geosite:category-example'
	list network 'tcp'
	list port '443'

config rule 'default'
	option default '1'
	option dns_profile 'secure_dns'
	option route 'direct'
```

可用的条件：

- `rule_set`：已启用的远程规则集 ID；
- `inbound`：本地 SOCKS、HTTP 或 Mixed 入口的 ID；
- `domain_match`：关键字，或 `full:`、`domain:`、`regexp:`、`geosite:` 开头；
- `ip_match`：CIDR 或 `geoip:`；
- `source_ip_cidr`、`source_mac_address`；
- `network`、`protocol`、`port`、`port_range`（`start:end` 格式）。

同一个字段的多个值是「或」，不同字段之间是「且」。`domain_match` 与 `rule_set` 同时参与路由和 DNS 规则投影；目标 IP、网络、协议和端口只影响流量走哪条路由，不影响选哪个 DNS 配置。

`geosite:` 和 `geoip:` 必须是安装包 manifest 里确实存在的分类，`geosite:steam@cn` 这种带属性的写法也按完整名称检查。Apply 在停掉当前配置之前，先检查需要的 Geo 文件是否存在，缺文件就直接报错。sing-box 启动时用本地文件，之后每 24 小时在后台检查 `https://gsh20040816.github.io/steer/geodata/latest/`。远端更新失败不影响已有数据，错误只记在 sing-box 日志里。

## 本地入口

支持 `socks`、`http`、`mixed`，只能监听回环地址：

```uci
config local_proxy 'local'
	option protocol 'mixed'
	option listen '127.0.0.1'
	option listen_port '1090'
```

## 订阅

### macOS 原生应用

左侧「订阅」管理所有来源。每行的「自动应用节点」可多选，上方「自动应用规则」只选一个订阅，也可以暂停。现有 Submelo 完整策略沿用一个链接，默认同时提供节点与规则。新增订阅、单独更换规则来源或开启节点更新时可直接点「保存并同步」。有其他未保存改动时先检查并保存，再点该行「同步」。仅保存不会立即下载。

- 节点库可查看「全部订阅」，也可按订阅筛选。合并库存保留每个节点的来源，不会把额外订阅的节点自动塞进托管的 Proxy 组。
- 选定规则来源后，成功同步才会替换上个来源的托管规则、默认出口、路由、规则集、DNS 及 WireGuard。保留本地规则和其他订阅的节点。换源不会转移旧隧道的本地访问授权。新来源缺少必要节点、校验失败或与本地引用冲突时，应先解决冲突再重试。
- 只同步规则时可使用现有节点。匹配依据是完整节点配置，优先使用同一来源。仅含直连和拦截的规则订阅可取消节点勾选。
- 取消选择会停止对应更新并保留上次导入的内容。两项均未选择的订阅暂停同步。删除订阅会清理其托管内容。
- 连接时，手动和定时同步均会在校验后自动应用。仅库存或元数据变动不会重载内核。运行策略改变时可能重建连接。有其他待应用的改动时请先检查变更。VPN 已断开时只保存，不会自动连接。
- 在 JSON 中，`auto_apply_nodes` 省略时为真，`auto_apply_rules` 省略时沿用 `mode == "policy"`。取消规则更新会保留 `mode`，以便继续识别已导入内容。多个旧版完整订阅同时提供规则时，请先选择唯一来源。

### 兼容模式

旧配置支持两种模式（`mode`）

- `nodes`（默认，可省略）：**仅节点模式**。只同步代理节点到节点存储，不改动现有的路由、DNS 与分流规则。
- `policy`：**完整分流策略模式**。支持订阅完整的 sing-box 策略配置（如 `submelo` 生成的 `nekobox-full.json`），在把节点写入节点存储的同时，自动同步远程规则集（`rule_sets`）、路由与多节点选优组（`routes`）、DNS 配置（`dns_profiles`）、托管 WireGuard 隧道（在支持 WireGuard 的平台如 macOS 上自动同步，在不支持的平台上自动跳过相关隧道与仅依赖它的规则）以及顺序分流规则与默认出口。

在 macOS 上，Submelo 的 NekoBox 完整配置可包含多条 WireGuard 隧道。额外网络须在 Submelo 文档中单独勾选并保存。请使用完整配置的专用导入链接，各通道的地址彼此独立。Steer 还会同步首条无额外条件的内联 `hosts` 查询，或首条只限定精确域名的查询。记录保存在对应订阅的 `dns_hosts` 中，仅支持精确域名映射到私网 IPv4/IPv6 地址，不能从文件加载。删除记录或切回仅节点模式后会清理对应映射。

```uci
config subscription 'public'
	option enabled '1'
	option name 'Public'
	option mode 'nodes'
	option url 'https://example.com/subscription'
	option update_interval '6h'

config subscription 'full_policy'
	option enabled '1'
	option name 'Full Policy'
	option mode 'policy'
	option url 'https://example.com/singbox-full.json'
	option update_interval '6h'
```

```sh
steer subscription update --id public
steer subscription status
steer subscription nodes [--id public]
steer subscription node --id public --node <node-id> --enabled 0
steer subscription clean --id public --node <node-id>
```

**节点存储**

订阅拿到的节点保存在订阅节点存储里，每个订阅一个文件，不进配置：

```text
OpenWrt  /etc/steer/subscription-nodes/<订阅 ID>.json
Linux    /var/lib/steer/subscription-nodes/<订阅 ID>.json
macOS    ~/Library/Group Containers/APP_GROUP_ID/Library/Application Support/Steer/state/subscription-nodes/<订阅 ID>.json
```

- 文件格式是 `{"schema_version": 1, "subscription_id": "…", "nodes": [...]}`，节点字段和配置里的一样，另外带 `source_subscription`、`source_fingerprint`、`pinned_stale`。文件权限 0600，原子写入，内容没变时不重写。
- 校验、编译、测试和状态用的是「配置 + 所有已配置订阅（不论是否启用）的存储节点」。配置里的节点不能带 `source_subscription`、`source_fingerprint`、`pinned_stale`，否则报 `SUBSCRIPTION_NODE_IN_CONFIG`。
- 配置里已经删掉的订阅，它的存储文件不再参与，下一次成功的保存（Linux、macOS）、Apply 或订阅更新后删除。删除订阅前，它的节点不能还被路由引用。

**订阅节点能做什么**

订阅节点只读，只能：

- **启用/停用**：只改存储，不改配置。写入前用完整配置校验，停用正被启用的路由引用的节点会被拒绝（`NODE_STILL_REFERENCED`）。
- **清理**过期节点：只能清理已经没有路由引用的 `pinned_stale` 节点（`subscription clean`）。
- **复制到我的节点**：在界面里把订阅节点复制成一个手动节点再编辑。复制结果保留全部协议字段和凭据，名称沿用原名，去掉三个来源字段，并且是启用的；新 ID 由界面分配。原订阅节点和路由都不变。

`subscription nodes` 和三端的读取接口返回同一个格式，每个节点都附带共享规则生成的 `manual_copy`（没有 `id`）：

```json
{"subscriptions": [{"id": "public", "nodes": [{"id": "public_0123456789ab", "enabled": true, "type": "socks", "…": "…", "source_subscription": "public", "manual_copy": {"enabled": true, "type": "socks", "…": "…"}}]}]}
```

失败时返回 `{"ok": false, "error_code": "…", "error": "…", "validation": {…}}`，错误码三端一样：`SUBSCRIPTION_NOT_FOUND`、`SUBSCRIPTION_NODE_NOT_FOUND`、`NODE_STILL_REFERENCED`、`SUBSCRIPTION_NODE_CURRENT`（清理当前节点）、`VALIDATION_FAILED`、`SUBSCRIPTION_NODE_STORE_FAILED`。

**更新时机**

- 新建订阅的默认更新周期是 `6h`。`update_interval` 留空表示只能手动更新。
- macOS 原生扩展在连接后约 20 秒首次检查，此后每 5 分钟检查一次。仅下载尚未更新或已到期的启用订阅。后台下载使用运行中的 DNS 和分流策略，可访问经 WireGuard 连接的私有订阅，无需启用本地代理。
- 用 `--id` 手动更新时不看周期。

**更新内容**

- URL 必须是 HTTP 或 HTTPS，可以是私网地址，可以重定向。
- 内容可以是逐行的分享链接，也可以是整段 Base64。
- 无效的节点跳过并计数。一个有效节点都没有时，这次更新算失败，保留上次的节点。
- 节点 ID 在多次更新之间保持不变，本地设置的启用状态也保留。
- 上游消失、又没有被路由引用的节点，这次更新直接删掉。被路由引用的保留下来，标为 `pinned_stale` 并给出警告，提醒尽快换掉引用。换掉之后，等下次更新自动删除，或者手动 `clean`。`clean` 不会顺带改路由。
- `mode` 为 `nodes`（或不写）时：订阅更新只写节点存储和状态，不改配置文件，不会自动 Apply。被路由引用的节点内容不会被更新改变，所以更新也不会改变正在运行的配置。
- `mode` 为 `policy` 时：代理节点同样只写入节点存储（绝不写入配置文件），同步生成的非节点策略对象带 `source_subscription` 标记并在通过平台校验后原子写回配置文件；仍保留用户自己添加的手动路由、远程规则集和分流规则。删除该策略订阅或切回 `nodes` 模式时，归属它的策略对象会自动清理，默认规则若指向被清理对象也会自动回退到可用的直连/手动配置。命令行同步后可执行 `steer apply` 生效。macOS 原生应用的自动应用行为见上文。

**状态字段**

三端用同一组字段：`never_fetched`、`last_success`（可能为空）、`last_failure`、`node_count`、`current`、`added`、`skipped`，以及每个节点的 `stale`。节点数量和过期节点来自节点存储；状态快照只记获取结果，不保存节点。失败只记时间和去掉敏感信息的摘要，不会覆盖上次成功的时间和节点。`stale.referenced_by` 列出还在引用它的路由。停用的订阅不能更新。

## Apply、状态和测试

```sh
steer validate
steer apply
steer health --timeout 10s
steer status
```

- `validate` 只做解码和配置校验。
- `apply` 还会检查 sing-box 能力、准备 Geo 数据、跑 sing-box/nftables 自带的配置检查、切换配置、做本地健康检查。新配置里影响运行的部分（`sing-box.json` 和平台的运行文件）和正在运行的完全相同、服务也健康时，只切换当前配置，不重启 sing-box；结果里的 `restarted` 为 `false`，界面提示「运行配置没有变化，未重启」。
- `status` 只返回当前运行配置的身份（generation、Intent 和运行时的 digest）、`healthy`，以及可选的 `last_apply`。草稿、已保存配置和校验结果都不在里面。

网络测试读取已保存配置里的三个网址，直接用设备当前的网络访问，Steer 没启用也能测：

```sh
steer probe --kind direct
steer probe --kind proxy
steer probe --kind speedtest
```

节点和路由测试读取已保存的配置，在回环地址上临时起一个 sing-box，不影响正在运行的配置：

```sh
steer probe --kind speedtest --node <node-id>
steer probe --kind speedtest --node <node-id> --download
steer probe --kind speedtest --route <route-id>
steer probe --kind speedtest --route <route-id> --download
```

**测试结果**

- 连接测试在内部记录 TCP、TLS、首字节、HTTP 状态和重试次数；下载测试记录字节数、耗时和速率。完整报告只留给后台排错，并去掉凭据、URL 路径和参数、进程信息。
- 每个「网络 / 节点 / 路由 + 测试类型」只保留最近一次结果。界面拿到的是后台算好的摘要：`scope/object_id/kind/tested_at/ok/stale/summary/error_summary`。界面只负责本地化时间和显示，不自己判断是否过期，也不自己算延迟或速率。
- 已保存配置或网络环境变了，旧结果标为过期。测试失败也会立即返回刚保存的结果。
- 网络测试成功只说明网址当时能访问，不说明走了哪个出口、用了哪个 DNS，也不说明没有 DNS 泄漏。节点和路由测试只验证那条临时链路，不说明你的规则会选中它。

## 版本升级

0.12.0 起只接受 schema 10。schema 9 的配置由内部命令 `steer _migrate` 自动迁移：把带 `source_subscription` 的节点按订阅写进节点存储（保留 ID、启用状态、指纹、过期标记和顺序），从配置里删掉，再把 schema 改成 10。迁移是幂等的，schema 10 的配置不做任何修改；迁移前后编译出的 `sing-box.json` 完全相同。来源订阅已经不在配置里的节点会留在配置里，变成手动节点，路由引用不受影响。

- OpenWrt：安装或升级软件包时由 uci-defaults 脚本和安装后脚本调用；`_start` 发现 schema 9 时也先迁移再启动。
- Linux：`steer.service`（`_run`）和 `steer web` 启动时发现 schema 9 先迁移；Arch 包的升级钩子也调用一次。
- macOS：应用或 Packet Tunnel 扩展首次读取或初始化 App Group 配置时发现 schema 9 自动迁移。

0.12.0 不能直接回退到 0.11.x：schema 10 的配置在旧版本上会被拒绝。要回退，先用 0.11.x 恢复 schema 9 的配置备份。

## 整设备直连（按 MAC）

Linux/OpenWrt 上，如果一条规则只有 `source_mac_address` 条件、并且指向直连，它会被编译成 TUN 的 `exclude_mac_address`：这台设备的 IPv4/IPv6 TCP、UDP、ICMP 全部不进 TUN，平台的本机 DNS 拦截也跳过它。这台设备发给外部 DNS 的查询不再经过 Steer，发给路由器自己的 DNS 查询照常由那个 DNS 服务处理。这样做还能在 Docker 对进入 TUN 的 UDP 做 MASQUERADE 之前认出设备，不会因为来源被改写而误走默认代理。

只有在这条规则之前没有可能命中同一台设备的非直连规则时，才会这样处理。其他 MAC 的规则、或者明确限定了本地代理入口的规则不算冲突。如果 MAC 规则还带了域名、IP、端口、协议、网络或入口条件，就按普通规则处理。需要整设备直连时，把纯 MAC 的直连规则放到可能冲突的代理/拒绝规则前面。

macOS 不生成这个选项。它和下面的 `direct_bypass` 互不相关。

## IPv6 内核直连（0.11.0）

`main.direct_bypass` 是可选字段，不写或写 `off` 就和以前一样。OpenWrt 写 `option direct_bypass 'dns'`，JSON 写 `"direct_bypass": "dns"`，LuCI 和 Linux 网页的基础设置里也有这个选项。macOS 不支持，开启会报错。

| 值 | 效果 |
|---|---|
| `off` | 先嗅探，再走完整的规则匹配。 |
| `static` | 根据 IP、来源网段、端口、传输层协议和已知的来源 MAC，提前判断一定走直连的流量。域名条件当作未知。 |
| `dns` | 在 `static` 基础上，用 DNS 反查得到的域名参与判断；查不到域名的仍当作未知。 |

**适用范围**

- 只对 Linux/OpenWrt 经 `auto_redirect` 的 IPv6 流量生效。规则里明确写的 TCP/UDP 条件照常按实际报文匹配。
- TCP/UDP 53 仍由 DNS 接管；IPv4 和显式的 HTTP/SOCKS/Mixed 入口不受影响。
- ICMP 的旁路是另一套机制，和这个选项无关。
- DNS 传输、订阅和测试的流量不会因为这个选项改走内核。

**判断规则**

- 前面的代理/拒绝规则必须能被确定排除。没有域名不等于域名规则不匹配。
- 前面的未知规则如果同样指向直连，不影响后面已经确定的直连。
- 例子：先有一条按域名走代理的规则，后面是 `geoip:cn → 直连`。没有域名时无法排除前一条，只能退回嗅探。
- 应用协议条件在预判阶段是未知的；但如果同一条规则里的端口、网络或来源网段明确不匹配，整条规则可以排除。
- 来源 MAC 匹配失败可能只是邻居表里没有记录，所以不能用它证明前面的 MAC 代理/拒绝规则不匹配。

**注意**

- `dns` 模式接受共享 IP、CNAME、缓存带来的域名歧义，结果不一定和之后的 SNI/Host 一致。
- 无法提前确定直连时，仍然先嗅探/解析，再从第一条规则开始完整匹配。
- 普通的直连出站不保证保留客户端的公网 IPv6。真正的内核直连还需要正常的 IPv6 转发、回程路由，并且中间没有改写来源地址。
