#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Ensure the active Xcode provides macOS SDK >= 26 (required for macOS 26 APIs
# guarded by #available(macOS 26.0, *)), selecting the newest installed Xcode
# 26+ bundle when the runner's default Xcode is older (for example on macos-15).
set -euo pipefail

sdk_version() {
    DEVELOPER_DIR="$1" xcrun --sdk macosx --show-sdk-version 2>/dev/null || true
}

current_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
current_ver=""
if [[ -n "$current_dir" ]]; then
    current_ver="$(sdk_version "$current_dir")"
fi
current_major="${current_ver%%.*}"
if [[ "$current_major" =~ ^[0-9]+$ ]] && (( current_major >= 26 )); then
    echo "Using active Xcode at $current_dir (macOS SDK $current_ver)"
    exit 0
fi

best_key=""
best_dir=""
best_ver=""
for app in /Applications/Xcode*.app; do
    [[ -d "$app/Contents/Developer" ]] || continue
    dir="$app/Contents/Developer"
    ver="$(sdk_version "$dir")"
    major="${ver%%.*}"
    if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 26 )); then
        key="${ver}|${app}"
        if [[ -z "$best_key" ]] || [[ "$(printf '%s\n%s\n' "$best_key" "$key" | sort -V | tail -n 1)" == "$key" ]]; then
            best_key="$key"
            best_dir="$dir"
            best_ver="$ver"
        fi
    fi
done

if [[ -z "$best_dir" ]]; then
    echo "No installed Xcode with macOS SDK >= 26 found under /Applications" >&2
    ls -ld /Applications/Xcode* >&2 || true
    exit 1
fi

echo "Selected Xcode at $best_dir (macOS SDK $best_ver)"
if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "DEVELOPER_DIR=$best_dir" >> "$GITHUB_ENV"
fi
