#!/bin/sh
# Build the local feed with the official OpenWrt SDK image without compiling
# upstream runtime dependencies (sing-box, firewall4, kernel kmods, etc.).

set -eu

cd /builder

phase() {
  printf '[sdk-phase] %s %s\n' "$(date -u +%FT%TZ)" "$1"
}

(umask 077 && printf '%s\n' "$OPENWRT_APK_PRIVATE_KEY" > private-key.pem)

phase feeds-update
mkdir -p feeds/luci
git -C feeds/luci init -q
git -C feeds/luci remote add origin https://github.com/openwrt/luci.git
git -C feeds/luci fetch --depth 1 origin 128a7812f4be233c5dd7f7466f534fd888785caf
git -C feeds/luci checkout -q FETCH_HEAD

cat > feeds.conf <<EOF
src-link luci /builder/feeds/luci
src-link $FEEDNAME /feed/
EOF
./scripts/feeds update "$FEEDNAME"
./scripts/feeds update -i

phase feed-install
for package in $PACKAGES; do
  ./scripts/feeds install -p "$FEEDNAME" -f "$package"
done

cat > .config <<'EOF'
CONFIG_ALL_KMODS=n
CONFIG_ALL_NONSHARED=n
CONFIG_PACKAGE_steer=m
CONFIG_PACKAGE_luci-app-steer=m
CONFIG_LUCI_LANG_zh_Hans=y
EOF
phase defconfig
make defconfig

# Build only host po2lmo for LuCI i18n compilation, then package steer and
# luci-app-steer directly without traversing upstream runtime DEPENDS.
phase host-po2lmo
make package/feeds/luci/luci-base/host/compile V=s -j "$(nproc)"

phase package-compile
for package in $PACKAGES; do
  make -C "package/feeds/$FEEDNAME/$package" TOPDIR=/builder compile V=s
done

phase mirror-sing-box
package_arch="$(make --no-print-directory val.ARCH_PACKAGES)"
repository_dir="bin/packages/$package_arch/$FEEDNAME"
mirrored_sing_box="$repository_dir/sing-box-${SING_BOX_MIRROR_PACKAGE_VERSION}.apk"
cp "$SING_BOX_UPSTREAM_APK" "$mirrored_sing_box"
staging_dir/host/bin/apk adbdump "$mirrored_sing_box" | sed '/^# sig /d' > upstream.dump
staging_dir/host/bin/apk --allow-untrusted adbsign \
  --reset-signatures \
  --sign-key private-key.pem \
  "$mirrored_sing_box"
staging_dir/host/bin/apk adbdump "$mirrored_sing_box" | sed '/^# sig /d' > mirrored.dump
# Re-signing must not change the official package metadata or payload.
cmp upstream.dump mirrored.dump
staging_dir/host/bin/apk --keys-dir /feed/keys verify "$mirrored_sing_box"

phase package-index
make package/index
staging_dir/host/bin/apk --keys-dir /feed/keys verify "$repository_dir/packages.adb"
# The signed index must contain exactly the four published packages.
staging_dir/host/bin/apk adbdump "$repository_dir/packages.adb" \
  | sed -n 's/^  - name: //p' | sort > index-packages.txt
printf '%s\n' luci-app-steer luci-i18n-steer-zh-cn sing-box steer | cmp - index-packages.txt

mkdir -p logs
mv bin logs "$ARTIFACTS_DIR/"
