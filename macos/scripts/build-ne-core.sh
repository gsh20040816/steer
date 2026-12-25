#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

# Xcode registers the finished app even on Build without Run. When the bundle
# identifiers match, PlugInKit can terminate the active provider at that point.
# Only guard the extension build phase. Standalone core builds stay usable.
if [ "${TARGET_NAME:-}" = SteerTunnel ] &&
   [ "${PRODUCT_BUNDLE_IDENTIFIER:-}" = "${STEER_TUNNEL_ID:-}" ] &&
   [ "${STEER_ALLOW_VPN_INTERRUPTION:-NO}" != YES ] &&
   { /usr/bin/pgrep -x -u "$(id -u)" SteerTunnel >/dev/null ||
     /usr/sbin/scutil --nc status Steer | /usr/bin/grep -Eq '^(Connected|Connecting|Disconnecting|Reasserting)$'; }; then
    echo 'error: Steer VPN 正在运行。Xcode 登记同名扩展可能中断连接。可单独运行核心和单元测试，或在维护窗口使用 STEER_ALLOW_VPN_INTERRUPTION=YES 构建。' >&2
    exit 1
fi

export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
macos_dir="$(CDPATH= cd -- "$script_dir/.." && pwd)"
repo_root="$(CDPATH= cd -- "$macos_dir/.." && pwd)"
out_dir="${STEER_NE_CORE_OUT:-$macos_dir/Build/SteerNECore}"
sing_box_version="${SING_BOX_VERSION:-$(awk '$1 == "github.com/sagernet/sing-box" {sub(/^v/, "", $2); print $2; exit}' "$repo_root/go/go.mod")}"
steer_version="${STEER_VERSION:-${MARKETING_VERSION:-0.16.0-alpha.10}}"
target_arch=arm64

if [ -d "/Applications/Xcode.app/Contents/Developer" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
	export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

mkdir -p "$out_dir"

feature_tags="with_clash_api,with_gvisor,with_naive_outbound,with_quic,with_utls,with_wireguard"
tags="$feature_tags,badlinkname,tfogo_checklinkname0"
stamp_value="$steer_version|$sing_box_version|$target_arch|$tags"
stamp_file="$out_dir/.build-stamp"

if [ "${STEER_FORCE_REBUILD:-0}" != "1" ] \
	&& [ -f "$out_dir/libsteerne.a" ] \
	&& [ -f "$out_dir/libsteerne.h" ] \
	&& [ -f "$out_dir/module.modulemap" ] \
	&& [ -f "$stamp_file" ] \
	&& [ "$(cat "$stamp_file")" = "$stamp_value" ] \
	&& [ ! "$0" -nt "$out_dir/libsteerne.a" ]; then
	newer_files="$(find "$repo_root/go" \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name 'ip-registration.gz' -o -name 'defaults.json' \) -newer "$out_dir/libsteerne.a" -print -quit)"
	if [ -z "$newer_files" ]; then
		exit 0
	fi
fi

(
	cd "$repo_root/go"
	go mod download "github.com/sagernet/cronet-go/lib/darwin_${target_arch}" >/dev/null
	cronet_dir="$(go list -m -f '{{.Dir}}' "github.com/sagernet/cronet-go/lib/darwin_${target_arch}")"
	cronet_archive="$cronet_dir/libcronet.a"
	if [ ! -f "$cronet_archive" ]; then
		printf 'Missing Cronet static archive at %s\n' "$cronet_archive" >&2
		exit 1
	fi

	CGO_ENABLED=1 \
	GOOS=darwin \
	GOARCH="$target_arch" \
	CGO_CFLAGS="-mmacosx-version-min=13.0" \
	CGO_LDFLAGS="-mmacosx-version-min=13.0" \
	go build \
		-trimpath \
		-buildmode=c-archive \
		-tags "$tags" \
		-ldflags "-checklinkname=0 -X 'github.com/sagernet/sing-box/constant.Version=$sing_box_version' -X 'github.com/steer-org/steer/go/internal/necore.SteerVersion=$steer_version' -X 'github.com/steer-org/steer/go/internal/necore.EmbeddedTagsCSV=$feature_tags' -s -w" \
		-o "$out_dir/libsteerne_go.a" \
		./cmd/steer-ne

	mv "$out_dir/libsteerne_go.h" "$out_dir/libsteerne.h"
	ZERO_AR_DATE=1 /usr/bin/libtool -static -no_warning_for_no_symbols \
		-o "$out_dir/libsteerne.a" \
		"$out_dir/libsteerne_go.a" \
		"$cronet_archive"
	rm -f "$out_dir/libsteerne_go.a"
)

cat > "$out_dir/module.modulemap" <<'EOF'
module CSteerNE {
    header "libsteerne.h"
    export *
}
EOF

printf '%s\n' "$stamp_value" > "$stamp_file"
printf 'Built Steer NE static core at %s/libsteerne.a (Steer %s, sing-box %s)\n' "$out_dir" "$steer_version" "$sing_box_version"
