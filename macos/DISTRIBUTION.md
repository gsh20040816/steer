# Steer 的 Homebrew 发布

面向 Apple Silicon 和 macOS 13 以上系统。旧版内置发布源不会随仓库转移而改变，已有安装请先查看[旧 Tap 迁移说明](https://github.com/steer-org/homebrew-tap#从旧-tap-迁移)。新安装执行：

```sh
brew tap steer-org/tap
brew install --cask steer-org/tap/steer
```

旧开发版用户先在 Steer 中断开并退出，把原来的 `/Applications/Steer.app` 移到备份位置，再用上述命令安装。保留原 App Group、钥匙串和 VPN 配置。首次连接从 Steer 发起，按系统提示允许网络扩展与 VPN 配置。等待授权或重启时，授权完成后再从 Steer 连接。

可在「网络与设置」关闭自动检查或设置自定义 HTTPS Cask 地址。安装仍校验构建时指定的发布仓库、签名团队和应用标识。默认在启动及运行期间检查公开 tap，每次成功检查后间隔 24 小时。可以在 Steer 菜单或菜单栏中手动检查。只匹配稳定版 Cask。更新提示提供一键运行、复制命令和稍后。终端等价命令为

```sh
/Applications/Steer.app/Contents/Resources/update-steer.command
```

脚本先刷新 Brew，下载并检验目标版本的 ZIP，再请求正常退出。它会等候保存对话框和 VPN 停止，最多 90 秒。确认进程退出、系统中 Steer 的 VPN 已全部断开后才升级。失败时保留配置，请查看终端错误。升级完成后只打开应用，不主动连接。已断开并退出时也可以使用 `brew update && brew upgrade --cask steer-org/tap/steer`。卸载前先在应用内卸载系统组件。

## 预览通道

`vX.Y.Z-alpha.N` 发布后同步到独立的 `steer@alpha` Cask，不影响稳定版用户。它与稳定版使用同一个应用标识和配置，两者不能同时安装。切换前先备份配置，断开 VPN 并退出 Steer：

```sh
brew uninstall --cask steer
brew install --cask steer-org/tap/steer@alpha
```

预览版不支持应用内更新，断开并退出后运行 `brew update && brew upgrade --cask steer-org/tap/steer@alpha`。正式版发布时，若它比当前预览版新，`steer@alpha` 也会更新到该正式版。退回稳定版时先卸载 `steer@alpha` 再安装 `steer`；如果预览版的系统扩展构建号更高，需先在应用内卸载系统组件。不保证旧版能读取预览版改过的配置。

## 首次发布的准备工作

官方仓库的 `release` 环境仅允许 `v*` 标签，不设置人工审核人。用标签规则集限制创建、修改和删除 `v*` 标签，只有组织 Owner 可例外。普通分支推送和 PR 不进入签名环境。能管理该环境或修改发布工作流的人员必须有权使用 Apple 开发团队凭据。

正式发布时，先等默认分支对应提交的 push CI 成功，再由任一 Owner 推送与包版本一致的 `vX.Y.Z` 标签。GitHub 托管的 macOS 运行器（优先 `macos-15`，失败或排队取消时自动回退到 `macos-latest`，并自动选用带 macOS 26+ SDK 的 Xcode）完成签名、公证和票据校验后，工作流会等待本次启用的构建全部成功，再创建 GitHub Release，校验已发布 ZIP 并更新稳定版 Tap。`vX.Y.Z-alpha.N` 标签只更新 `steer@alpha`，其他预发布标签不更新 Tap。

Environment Variables：`APPLE_TEAM_ID`、`APP_BUNDLE_ID`、`TUNNEL_BUNDLE_ID`（以主应用 ID 加点开头）、`APP_GROUP_ID` 和 `HOMEBREW_TAP_REPOSITORY`（例如 `owner/homebrew-tap`）必填。Release 来源自动使用当前 `github.repository`；本地打包用 `RELEASE_REPOSITORY=owner/repo`。可选 `GEODATA_URL`（HTTPS tar.zst）及 `NRO_URL`；默认值在 `go/internal/sources/defaults.json`。更换已有应用的签名身份或 App Group 会影响升级及用户数据访问，原发布方应沿用原值。

仅发布 macOS 时，在这个 Environment 中设置 `STEER_MACOS_ONLY=true`。这会跳过 OpenWrt、Linux 和 Pages 发布，保留版本一致性及 默认分支 CI 检查。未设置时沿用多平台流程，还需要原来的 `OPENWRT_APK_PRIVATE_KEY` 和 匹配的 keys/steer-apk.pem、已有 pages 分支和 Pages 权限。

1. 使用开发团队 `APPLE_TEAM_ID` 的 Developer ID Application 证书及匹配私钥。为 `APP_BUNDLE_ID` 和 `TUNNEL_BUNDLE_ID` 分别创建 Developer ID 描述文件。两者都要允许 Network Extensions 的 `packet-tunnel-provider-systemextension` 和 App Groups 的 `APP_GROUP_ID`。主程序还需 System Extension 安装权限。开发用 Xcode 自动签名与正式签名分开。
2. 使用 App Store Connect 团队 API 密钥提供公证权限。证书和密钥只通过 GitHub Actions Secrets 提供，切勿放进代码、聊天或构建产物。限制能推送版本标签的人员，保护 默认分支 和发布工作流。
3. 初始化公开的 `owner/homebrew-tap` 仓库，至少有一个默认分支提交（例如 README）。为此仓库单独配置仅该仓库的 Contents 读写权限，允许更新默认分支。工作流只更新 `Casks/steer.rb` 和 `Casks/steer@alpha.rb`，首次发布时自动创建。无需在官方 cask 仓库提交。
4. 在 `release` 中配置以下 Environment Secrets。二进制文件使用单行 Base64。

| 名称 | 用途 |
|---|---|
| APPLE_CERTIFICATE_P12_BASE64 | Developer ID Application 证书及私钥的加密 P12 |
| APPLE_CERTIFICATE_PASSWORD | P12 导出密码 |
| APPLE_APP_PROVISION_PROFILE_BASE64 | 主程序 Developer ID 描述文件 |
| APPLE_TUNNEL_PROVISION_PROFILE_BASE64 | 系统扩展 Developer ID 描述文件 |
| APPLE_NOTARY_KEY_BASE64 | 团队 API 密钥的 p8 文件 |
| APPLE_NOTARY_KEY_ID | API Key ID |
| APPLE_NOTARY_ISSUER_ID | 团队 Issuer ID |

## Homebrew 授权（GitHub App + OIDC）

1. 在源码所属组织创建私有 GitHub App，仅安装到同组织的 Tap，权限为 Contents 读写、Metadata 只读。不需要 Webhook、个人令牌或 App 私钥。
2. 创建独立的 `homebrew` Environment，只允许源码仓库的默认分支（官方为 `master`）。设置两个 Variables：`HOMEBREW_APP_CLIENT_ID`（公开的 Client ID）和 `HOMEBREW_TAP_REPOSITORY`（与 release 中相同）。这里不保存 Apple 凭据。
3. App → Credentials → Workload federation：仅允许源码仓库默认分支的 `.github/workflows/homebrew.yml`、`workflow_dispatch` 事件；附加 `environment_node_id` 等于 `gh api repos/OWNER/REPO/environments/homebrew --jq .node_id` 的结果。重建环境或更名默认分支后需更新策略。
4. 稳定版发布先调度 `check` 检查授权和版本，发布后调度 `publish`，两次均等待结果。手动检查时用默认模式 `check` 和不低于现有 Cask 的稳定版标签，不会写入。每次运行单独获取短期安装令牌并在结束后撤销。
5. 发布模式要求非草稿、非预发布版本，校验 ZIP 的 SHA256 和 GitHub 构建来源证明（源码仓库、release.yml、标签、提交和托管运行器）。禁止用未经证明的历史安装包重写 Cask。

## macOS CI 自托管机器

GitHub 托管的 macOS 机器紧张时，CI 的 macOS 任务可能因排不到机器而被取消。因此 CI 优先把 `macos.yml` 派给在线的自托管 Mac 并等待结果，没有成功时再用 `macos-latest` 跑一遍。

1. 在 Apple 芯片的 Mac 上安装 Xcode，把 runner 注册到本仓库（不是组织），标签填 `steer-mac`。
2. 在仓库所属组织创建专用私有 GitHub App（不要复用发布 App），关闭 Webhook，仅安装到本仓库，Repository permissions 只给 Administration 只读，生成私钥。用 `gh variable set MACOS_RUNNER_APP_CLIENT_ID` 存 Client ID，用 `gh secret set MACOS_RUNNER_APP_PRIVATE_KEY < app.pem` 存私钥。每次运行按需签发仅含 Administration 只读权限的短期安装令牌，并在任务结束后自动撤销。（CI 覆盖任意分支 push 与同仓库 PR，因此使用 App 私钥而非绑定单一分支的 OIDC 联邦。）

- 未设置 App 凭据、令牌获取或查询失败、或机器离线时，直接使用 `macos-latest`。停止 Mac 上的 runner 服务即可停用。
- 选中后机器离线约 2 分钟、30 分钟内没有完成（含排队）或测试失败时，取消自托管运行并改用 `macos-latest`，以后者的结果为准。
- push、手动触发和本仓库分支的 PR 可以使用自托管机器。fork PR、签名、公证和发布始终使用 GitHub 托管机器。
- 工作流里的条件只防误用，不是安全边界：fork PR 可以自行修改工作流。仓库必须保持“所有外部贡献者的工作流都需审批”，批准前检查改动。这台 Mac 使用专用的非管理员账户，不保存个人数据、证书或密钥。

## 发布和验证

- 沿用原有多平台发布工作流与版本一致性检查。将版本同步到打包文件并通过 默认分支 CI，使用新的稳定版标签 `vX.Y.Z`。预发布标签只发布预览产物，不覆盖稳定版 Cask。
- `package-ne-zip.sh` 检查凭据、证书和两个描述文件，先签系统扩展，再签应用。使用 hardened runtime 和时间戳。提交临时 ZIP 后必须获得 Apple 的 Accepted。把票据附到应用，验证，再重新压缩。对解压结果复验签名、票据和 Gatekeeper。任一步失败都会阻止发布。
- Release 发布后，独立的 homebrew 任务重新下载 `steer-macos-arm64.zip` 和 `SHA256SUMS`，验证后计算哈希、更新并回读 Cask。拒绝降级和替换同版本归档。若写入失败，原 Cask 仍然有效，修复权限后只重跑失败任务，避免重新签名同一版本。
- 首次对外发布前，先用测试机验证已公证构建。检查首次授权、系统扩展替换、旧配置导入、断开重连、订阅与出口、热重载回滚和退出。断开 VPN 后扩展进程可能仍由系统管理，使用 `scutil --nc status Steer` 确认会话为 Disconnected。再次打开不得因为更新脚本自动连接。
- 每次本地构建或重装需要替换系统扩展时，请递增 `STEER_BUILD_NUMBER`（`CURRENT_PROJECT_VERSION`）；系统扩展的 `NEMachServiceName` 会附带该构建号，避免 macOS 26 原地替换扩展时发生 Mach 服务名冲突。
- 离线预检可运行 `python3 tests/check-macos-distribution.py` 和 `python3 tests/check-release-consistency.py`。这些测试不使用签名凭据，也不会联系 Apple 或 GitHub。
