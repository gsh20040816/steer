#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cask=bovmelo/tap/steer
app=/Applications/Steer.app
fail() { echo "更新已停止。$*" >&2; exit 1; }
trap 'echo "更新失败，请检查上方错误。配置已保留。" >&2' ERR
command -v brew >/dev/null || fail "未找到 Homebrew。"
echo "正在刷新 Homebrew。下载和校验完成后将退出 Steer，VPN 连接会中断。"
brew update
export HOMEBREW_NO_AUTO_UPDATE=1
brew list --cask --versions "$cask" | grep -Eq '^([^ ]*/)?steer [0-9]' ||
    fail "请先用 Homebrew 安装 Steer。"
result=0
outdated=$(brew outdated --cask --quiet "$cask") || result=$?
[[ "$result" == 0 || ( "$result" == 1 && "$outdated" == "steer" ) ]] || fail "无法确认 Cask 更新状态。"
if [[ -z "$outdated" ]]; then
    echo "Homebrew 尚无可用更新，保留当前连接。"
    exit 0
fi
echo "正在下载并校验 Steer…"
brew fetch --cask "$cask"
archive=$(brew --cache --cask "$cask")
info=$(brew info --cask --json=v2 "$cask")
version=$(plutil -extract casks.0.version raw -o - - <<< "$info")
checksum=$(plutil -extract casks.0.sha256 raw -o - - <<< "$info")
url=$(plutil -extract casks.0.url raw -o - - <<< "$info")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$url" == "https://github.com/Bovmelo/steer/releases/download/v$version/steer-macos-arm64.zip" ]] ||
    fail "Cask 版本或下载地址不正确。"
[[ -f "$archive" && "$(shasum -a 256 "$archive" | awk '{print $1}')" == "$checksum" ]] ||
    fail "安装包校验失败。"
echo "已缓存 $version。正在请求 Steer 完全断开 VPN 并退出…"
# NSRunningApplication uses the normal quit path including the draft guard.
osascript -l JavaScript -e 'ObjC.import("AppKit"); const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.bovmelo.steer"); for (let i=0;i<apps.count;i++) apps.objectAtIndex(i).terminate'
disconnected() {
    local listing
    listing=$(scutil --nc list) || return 1
    [[ "$listing" == *"Available network connection services"* ]] || return 1
    awk '/com\.bovmelo\.steer[.)\]]| "Steer" / && !/\(Disconnected\)/ { exit 1 }' <<< "$listing"
}
stopped() {
    if pgrep -x -u "$(id -u)" Steer >/dev/null; then return 1; else [[ $? == 1 ]] || return 1; fi
    disconnected
}
for ((attempt=0;attempt<90;attempt++)); do
    if stopped; then break; fi
    sleep 1
done
stopped || fail "应用仍在运行或 VPN 未完全断开，没有安装更新。"
[[ "$(brew --cache --cask "$cask")" == "$archive" && -f "$archive" ]] || fail "下载缓存已变动。"
echo "正在通过 Homebrew 安装 $version…"
brew upgrade --cask "$cask"
[[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$version" ]] ||
    fail "版本未更新，请查看 Homebrew 提示。"
codesign --verify --deep --strict "$app"
echo "更新完成，重新打开 Steer。"
open "$app"
