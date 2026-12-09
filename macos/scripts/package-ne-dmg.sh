#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
macos_dir="$(CDPATH= cd -- "$script_dir/.." && pwd)"
repo_root="$(CDPATH= cd -- "$macos_dir/.." && pwd)"

version="${STEER_VERSION:-0.15.8}"
marketing_version="${version%%-*}"
build_number="${STEER_BUILD_NUMBER:-1}"
source_tag="${STEER_SOURCE_TAG:-HEAD}"
source_revision="${STEER_SOURCE_REVISION:-$(git -C "$repo_root" rev-parse HEAD)}"
sing_box_version="${STEER_SING_BOX_VERSION:-$(awk '$1 == "github.com/sagernet/sing-box" {sub(/^v/, "", $2); print $2; exit}' "$repo_root/go/go.mod")}"
geo_sha256="${STEER_GEO_MANIFEST_SHA256:-none}"
output_dir="${STEER_OUTPUT_DIRECTORY:-$repo_root/dist-macos}"
target_arch=arm64

work_dir="$(mktemp -d)"
keychain_path=""

cleanup() {
	if [ -n "$keychain_path" ] && [ -f "$keychain_path" ]; then
		security delete-keychain "$keychain_path" 2>/dev/null || true
	fi
	rm -rf "$work_dir"
}
trap cleanup EXIT HUP INT TERM

derived_data="$work_dir/DerivedData"
STEER_VERSION="$version" \
STEER_MARKETING_VERSION="$marketing_version" \
STEER_BUILD_NUMBER="$build_number" \
SING_BOX_VERSION="$sing_box_version" \
STEER_CONFIGURATION=Release \
STEER_DERIVED_DATA="$derived_data" \
STEER_UNSIGNED_BUILD=1 \
"$script_dir/build-ne-app.sh"

app="$work_dir/Steer.app"
ditto "$derived_data/Build/Products/Release/Steer.app" "$app"

sing_box_dir="$(cd "$repo_root/go" && go mod download github.com/sagernet/sing-box >/dev/null && go list -m -f '{{.Dir}}' github.com/sagernet/sing-box)"
cronet_dir="$(cd "$repo_root/go" && go mod download github.com/sagernet/cronet-go >/dev/null && go list -m -f '{{.Dir}}' github.com/sagernet/cronet-go)"
for required_license in "$repo_root/LICENSE" "$sing_box_dir/LICENSE" "$cronet_dir/LICENSE"; do
	if [ ! -f "$required_license" ]; then
		printf 'Missing required license file: %s\n' "$required_license" >&2
		exit 1
	fi
done

licenses_dir="$app/Contents/Resources/LICENSES"
mkdir -p "$licenses_dir"
install -m 0644 "$repo_root/LICENSE" "$licenses_dir/Steer-GPL-3.0.txt"
install -m 0644 "$sing_box_dir/LICENSE" "$licenses_dir/sing-box-GPL-3.0.txt"
install -m 0644 "$cronet_dir/LICENSE" "$licenses_dir/cronet-go-BSD-3-Clause.txt"

signing_mode="ad-hoc"

any_apple_signing=0
if [ -n "${APPLE_CERTIFICATE_P12_BASE64:-}" ] \
	|| [ -n "${APPLE_APP_PROVISION_PROFILE_BASE64:-}" ] \
	|| [ -n "${APPLE_TUNNEL_PROVISION_PROFILE_BASE64:-}" ]; then
	any_apple_signing=1
fi

has_apple_signing=0
if [ -n "${APPLE_CERTIFICATE_P12_BASE64:-}" ] \
	&& [ -n "${APPLE_APP_PROVISION_PROFILE_BASE64:-}" ] \
	&& [ -n "${APPLE_TUNNEL_PROVISION_PROFILE_BASE64:-}" ]; then
	has_apple_signing=1
fi

if [ "$any_apple_signing" -eq 1 ] && [ "$has_apple_signing" -ne 1 ]; then
	printf 'Apple signing secrets are only partially configured. APPLE_CERTIFICATE_P12_BASE64, APPLE_APP_PROVISION_PROFILE_BASE64, and APPLE_TUNNEL_PROVISION_PROFILE_BASE64 must all be provided.\n' >&2
	exit 1
fi

if [ "${STEER_REQUIRE_APPLE_SIGNING:-0}" = "1" ] && [ "$has_apple_signing" -ne 1 ]; then
	printf 'STEER_REQUIRE_APPLE_SIGNING=1 but Apple Network Extension signing secrets are missing. Refusing to publish an ad-hoc signed DMG whose PacketTunnelProvider cannot activate on macOS.\n' >&2
	exit 1
fi

if [ "$has_apple_signing" -eq 1 ]; then
	p12_file="$work_dir/cert.p12"
	app_profile="$work_dir/app.provisionprofile"
	tunnel_profile="$work_dir/tunnel.provisionprofile"
	keychain_path="$work_dir/steer-signing.keychain-db"
	keychain_password="$(uuidgen)"

	printf '%s' "$APPLE_CERTIFICATE_P12_BASE64" | base64 --decode > "$p12_file"
	printf '%s' "$APPLE_APP_PROVISION_PROFILE_BASE64" | base64 --decode > "$app_profile"
	printf '%s' "$APPLE_TUNNEL_PROVISION_PROFILE_BASE64" | base64 --decode > "$tunnel_profile"

	security create-keychain -p "$keychain_password" "$keychain_path"
	security set-keychain-settings -lut 21600 "$keychain_path"
	security unlock-keychain -p "$keychain_password" "$keychain_path"
	security import "$p12_file" -k "$keychain_path" -P "${APPLE_CERTIFICATE_PASSWORD:-}" -T /usr/bin/codesign -T /usr/bin/security
	# shellcheck disable=SC2046
	security list-keychains -d user -s "$keychain_path" $(security list-keychains -d user | tr -d '"')
	security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain_path" >/dev/null

	identity="${APPLE_CODESIGN_IDENTITY:-}"
	if [ -z "$identity" ]; then
		identity="$(security find-identity -v -p codesigning "$keychain_path" | awk -F'"' 'NR==1 {print $2}')"
	fi
	if [ -z "$identity" ]; then
		printf 'No valid code signing identity found in imported APPLE_CERTIFICATE_P12_BASE64.\n' >&2
		exit 1
	fi
	case "$identity" in
		"Developer ID Application"*)
			printf 'Error: %s cannot activate an App Extension (packet-tunnel-provider .appex) on macOS (Apple TN3134).\nUse an "Apple Development" certificate + Development Provisioning Profiles for registered-device DMGs.\n' "$identity" >&2
			exit 1
			;;
	esac

	security cms -D -i "$app_profile" > "$work_dir/app-profile.plist"
	security cms -D -i "$tunnel_profile" > "$work_dir/tunnel-profile.plist"
	team_id="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$work_dir/app-profile.plist")"
	app_identifier="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$work_dir/app-profile.plist")"
	tun_identifier="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$work_dir/tunnel-profile.plist")"

	app_ent="$work_dir/SteerApp.signed.entitlements"
	tun_ent="$work_dir/SteerTunnel.signed.entitlements"
	cp "$macos_dir/SteerApp/SteerApp.entitlements" "$app_ent"
	cp "$macos_dir/SteerTunnel/SteerTunnel.entitlements" "$tun_ent"
	/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team_id" "$app_ent"
	/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $app_identifier" "$app_ent"
	/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team_id" "$tun_ent"
	/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $tun_identifier" "$tun_ent"

	install -m 0644 "$tunnel_profile" "$app/Contents/PlugIns/SteerTunnel.appex/Contents/embedded.provisionprofile"
	install -m 0644 "$app_profile" "$app/Contents/embedded.provisionprofile"

	codesign --force --options runtime --timestamp \
		--keychain "$keychain_path" \
		--entitlements "$tun_ent" \
		--sign "$identity" \
		"$app/Contents/PlugIns/SteerTunnel.appex"

	codesign --force --options runtime --timestamp \
		--keychain "$keychain_path" \
		--entitlements "$app_ent" \
		--sign "$identity" \
		"$app"

	codesign --verify --deep --strict --verbose=2 "$app"
	signing_mode="$identity (team $team_id)"
else
	codesign --force --sign - --timestamp=none "$app/Contents/PlugIns/SteerTunnel.appex"
	codesign --force --sign - --timestamp=none "$app"
	codesign --verify --deep --strict "$app"
fi

mkdir -p "$output_dir"
dmg_path="$output_dir/steer-macos-$target_arch.dmg"
dmg_root="$work_dir/dmg"
mkdir -p "$dmg_root"
ditto "$app" "$dmg_root/Steer.app"
ln -s /Applications "$dmg_root/Applications"
hdiutil create \
	-volname "Steer $version" \
	-srcfolder "$dmg_root" \
	-format UDZO \
	-ov \
	"$dmg_path"

if [ "$has_apple_signing" -eq 1 ]; then
	codesign --force --timestamp --keychain "$keychain_path" --sign "$identity" "$dmg_path"
fi

app_build_version="$(xcrun vtool -show-build "$app/Contents/MacOS/Steer")"
app_sdk="$(printf '%s\n' "$app_build_version" | awk '$1 == "sdk" {print $2; exit}')"
xcode_ver="$(xcodebuild -version | tr '\n' ' ' | sed 's/ $//')"
swift_ver="$(swift --version 2>/dev/null | head -n 1)"
go_ver="$(go version)"

cat > "$output_dir/BUILD-METADATA.txt" <<EOF
Steer version: $version
Source tag: $source_tag
Source revision: $source_revision
Target architecture: $target_arch
Minimum macOS: 13.0
macOS SDK: ${app_sdk:-unknown}
Xcode: $xcode_ver
Swift: $swift_ver
Go: $go_ver
sing-box version: $sing_box_version
Geo manifest SHA256: $geo_sha256
Signing: $signing_mode
EOF

printf 'Packaged %s (Signing: %s)\n' "$dmg_path" "$signing_mode"
