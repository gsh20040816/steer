# Steer 的 Homebrew 发布

面向 Apple Silicon 和 macOS 13 以上系统。执行：

```sh
brew tap bovmelo/tap
brew install --cask bovmelo/tap/steer
```

旧开发版用户先在 Steer 中断开并退出，把原来的 `/Applications/Steer.app` 移到备份位置，再用上述命令安装。保留原 App Group、钥匙串和 VPN 配置。首次连接从 Steer 发起，按系统提示允许网络扩展与 VPN 配置。等待授权或重启时，授权完成后再从 Steer 连接。

应用在启动及运行期间检查公开 tap，每次成功检查后间隔 24 小时。可以在 Steer 菜单或菜单栏中手动检查。只匹配稳定版 Cask。更新提示提供一键运行、复制命令和稍后。终端等价命令为

```sh
/Applications/Steer.app/Contents/Resources/update-steer.command
```

脚本先刷新 Brew，下载并检验目标版本的 ZIP，再请求正常退出。它会等候保存对话框和 VPN 停止，最多 90 秒。确认进程退出、系统中 Steer 的 VPN 已全部断开后才升级。失败时保留配置，请查看终端错误。升级完成后只打开应用，不主动连接。已断开并退出时也可以使用 `brew update && brew upgrade --cask bovmelo/tap/steer`。卸载前先在应用内卸载系统组件。

## Bovmelo/steer 的本机签名流程

稳定版先等同一提交的 master 推送 CI 成功，再创建新的 `vX.Y.Z` 标签。推送标签时 Actions 仍验证提交和版本，但不会重复构建。不要移动旧标签。

在发布 Mac 上从该提交构建、签名并公证，附加票据后重新打包并解压复验。只发布 `steer-macos-arm64.zip`、`BUILD-METADATA.txt` 和 `SHA256SUMS`。从 GitHub 重下载并核对后，才更新公开 tap 中的 `Casks/steer.rb`，再回读版本和校验值。签名私钥和 Apple API 密钥留在本机。

## 可选的云端构建流程（仅供单独配置的环境）

仅发布 macOS 时，在源码仓库的 Actions Variables 中设置 `STEER_MACOS_ONLY=true`。这会跳过 OpenWrt、Linux 和 Pages 发布，保留版本一致性及 master CI 检查。未设置时沿用多平台流程，还需要原来的 `OPENWRT_APK_PRIVATE_KEY` 和 Pages 权限。

1. 使用开发团队 `LAZVVSZ5H6` 的 Developer ID Application 证书及匹配私钥。为 `com.bovmelo.steer` 和 `com.bovmelo.steer.packet-tunnel` 分别创建 Developer ID 描述文件。两者都要允许 Network Extensions 的 `packet-tunnel-provider-systemextension` 和 App Groups 的 `group.com.bovmelo.steer`。主程序还需 System Extension 安装权限。开发用 Xcode 自动签名与正式签名分开。
2. 使用 App Store Connect 团队 API 密钥提供公证权限。证书和密钥只通过 GitHub Actions Secrets 提供，切勿放进代码、聊天或构建产物。限制能推送版本标签的人员，保护 master 和发布工作流。
3. 初始化公开的 `Bovmelo/homebrew-tap` 仓库，至少有一个默认分支提交（例如 README）。为此仓库单独配置仅该仓库的 Contents 读写权限，允许更新默认分支。工作流只更新 `Casks/steer.rb`，首次发布时自动创建。无需在官方 cask 仓库提交。
4. 在 `Bovmelo/steer` 中配置以下 Actions Secrets。二进制文件使用单行 Base64。

| 名称 | 用途 |
|---|---|
| APPLE_CERTIFICATE_P12_BASE64 | Developer ID Application 证书及私钥的加密 P12 |
| APPLE_CERTIFICATE_PASSWORD | P12 导出密码 |
| APPLE_APP_PROVISION_PROFILE_BASE64 | 主程序 Developer ID 描述文件 |
| APPLE_TUNNEL_PROVISION_PROFILE_BASE64 | 系统扩展 Developer ID 描述文件 |
| APPLE_NOTARY_KEY_BASE64 | 团队 API 密钥的 p8 文件 |
| APPLE_NOTARY_KEY_ID | API Key ID |
| APPLE_NOTARY_ISSUER_ID | 团队 Issuer ID |
| HOMEBREW_TAP_TOKEN | 只允许写入上述 tap 的细粒度令牌 |

## 发布和验证

- 沿用原有多平台发布工作流与版本一致性检查。将版本同步到打包文件并通过 master CI，使用新的稳定版标签 `vX.Y.Z`。预发布标签只发布预览产物，不覆盖稳定版 Cask。
- `package-ne-zip.sh` 检查凭据、证书和两个描述文件，先签系统扩展，再签应用。使用 hardened runtime 和时间戳。提交临时 ZIP 后必须获得 Apple 的 Accepted。把票据附到应用，验证，再重新压缩。对解压结果复验签名、票据和 Gatekeeper。任一步失败都会阻止发布。
- Release 发布后，独立的 homebrew 任务重新下载 `steer-macos-arm64.zip` 和 `SHA256SUMS`，验证后计算哈希、更新并回读 Cask。拒绝降级和替换同版本归档。若写入失败，原 Cask 仍然有效，修复权限后只重跑失败任务，避免重新签名同一版本。
- 首次对外发布前，先用测试机验证已公证构建。检查首次授权、系统扩展替换、旧配置导入、断开重连、订阅与出口、热重载回滚和退出。断开 VPN 后扩展进程可能仍由系统管理，使用 `scutil --nc status Steer` 确认会话为 Disconnected。再次打开不得因为更新脚本自动连接。
- 离线预检可运行 `python3 tests/check-macos-distribution.py` 和 `python3 tests/check-release-consistency.py`。这些测试不使用签名凭据，也不会联系 Apple 或 GitHub。
