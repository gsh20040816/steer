#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
umask 077
scripts=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$scripts/../.." && pwd)
version=${STEER_VERSION:-0.16.0-alpha.10}
output=${STEER_OUTPUT_DIRECTORY:-$root/dist-macos}
for name in APPLE_TEAM_ID APP_BUNDLE_ID TUNNEL_BUNDLE_ID APP_GROUP_ID HOMEBREW_TAP_REPOSITORY RELEASE_REPOSITORY \
    STEER_BUILD_NUMBER STEER_GEODATA_DIRECTORY APPLE_CERTIFICATE_P12_BASE64 \
    APPLE_CERTIFICATE_PASSWORD APPLE_APP_PROVISION_PROFILE_BASE64 APPLE_TUNNEL_PROVISION_PROFILE_BASE64 \
    APPLE_NOTARY_KEY_BASE64 APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID; do
    [[ -n "${!name:-}" ]] || { echo "Missing required $name" >&2; exit 1; }
done
[[ "$STEER_BUILD_NUMBER" =~ ^[1-9][0-9]*$ && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]]
[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ && "$APP_BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]
[[ "$TUNNEL_BUNDLE_ID" == "$APP_BUNDLE_ID".* && "$TUNNEL_BUNDLE_ID" =~ ^[A-Za-z0-9.-]+$ ]]
[[ "$APP_GROUP_ID" =~ ^group\.[A-Za-z0-9.-]+$ ]]
[[ "$HOMEBREW_TAP_REPOSITORY" =~ ^[A-Za-z0-9-]+/homebrew-[A-Za-z0-9_.-]+$ ]]
[[ "$RELEASE_REPOSITORY" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ ]]
[[ "$APPLE_NOTARY_KEY_ID" =~ ^[A-Za-z0-9]+$ ]]
[[ -s "$STEER_GEODATA_DIRECTORY/manifest.json" ]]
work=$(mktemp -d)
chain="$work/release.keychain-db"
original=()
while IFS= read -r path; do
    [[ -z "$path" ]] || original+=("$path")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.+)"$/\1/')
[[ ${#original[@]} -gt 0 ]]
cleanup() {
    if [[ -f "$chain" ]]; then
        security list-keychains -d user -s "${original[@]}" || true
        security delete-keychain "$chain" || true
    fi
    if [[ -n "$work" && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# No credentials in build subprocesses.
printf '%s' "$APPLE_CERTIFICATE_P12_BASE64" | base64 -D > "$work/id.p12"
printf '%s' "$APPLE_APP_PROVISION_PROFILE_BASE64" | base64 -D > "$work/app.profile"
printf '%s' "$APPLE_TUNNEL_PROVISION_PROFILE_BASE64" | base64 -D > "$work/tunnel.profile"
key="$work/AuthKey_$APPLE_NOTARY_KEY_ID.p8"
printf '%s' "$APPLE_NOTARY_KEY_BASE64" | base64 -D > "$key"
password=$APPLE_CERTIFICATE_PASSWORD
unset APPLE_CERTIFICATE_PASSWORD APPLE_CERTIFICATE_P12_BASE64 APPLE_APP_PROVISION_PROFILE_BASE64 \
    APPLE_TUNNEL_PROVISION_PROFILE_BASE64 APPLE_NOTARY_KEY_BASE64
umask 022
STEER_VERSION="$version" STEER_MARKETING_VERSION="${version%%-*}" STEER_UNSIGNED_BUILD=1 \
    STEER_CONFIGURATION=Release STEER_DERIVED_DATA="$work/build" "$scripts/build-ne-app.sh"
app="$work/Steer.app"
ditto "$work/build/Build/Products/Release/Steer.app" "$app"
ext="$app/Contents/Library/SystemExtensions/$TUNNEL_BUNDLE_ID.systemextension"
[[ -d "$ext" && -x "$app/Contents/Resources/update-steer.command" && -s "$app/Contents/Resources/geodata-seed/manifest.json" ]]
licenses="$app/Contents/Resources/LICENSES"
mkdir -p "$licenses"
install -m 0644 "$root/LICENSE" "$licenses/Steer-GPL-3.0.txt"
for module in sing-box cronet-go; do
    dir=$(cd "$root/go" && go list -m -f '{{.Dir}}' "github.com/sagernet/$module")
    [[ -n "$dir" ]]
    install -m 0644 "$dir/LICENSE" "$licenses/$module.txt"
done
chainpass=$(openssl rand -hex 28)
security create-keychain -p "$chainpass" "$chain"
security list-keychains -d user -s "$chain" "${original[@]}"
security set-keychain-settings -lut 7200 "$chain"
security unlock-keychain -p "$chainpass" "$chain"
security import "$work/id.p12" -P "$password" -T /usr/bin/codesign -k "$chain" >/dev/null
unset password
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$chainpass" "$chain" >/dev/null
fingerprint=$(security find-identity -v -p codesigning "$chain" |
    awk -v team="$APPLE_TEAM_ID" '/"Developer ID Application: / && index($0, "(" team ")") {print $2}')
[[ "$fingerprint" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "Need one valid Developer ID Application identity" >&2; exit 1; }
sign() {
    local bundle=$1 profile=$2 target=$3
    install -m 0644 "$work/$profile.profile" "$bundle/Contents/embedded.provisionprofile"
    python3 "$scripts/distribution-profile.py" "$bundle" "$root/macos/$target/$target.entitlements" "$fingerprint" "$work/$profile.plist"
    codesign --force --keychain "$chain" --options runtime --timestamp --sign "$fingerprint" \
        --entitlements "$work/$profile.plist" "$bundle"
    codesign --verify --strict --verbose=2 "$bundle"
    codesign -dv --verbose=4 "$bundle" 2>&1 | grep '^Authority=Developer ID Application:'
}
sign "$ext" tunnel SteerTunnel
sign "$app" app SteerApp
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent --sequesterRsrc "$app" "$work/submit.zip"
xcrun notarytool submit "$work/submit.zip" --key "$key" --key-id "$APPLE_NOTARY_KEY_ID" \
    --issuer "$APPLE_NOTARY_ISSUER_ID" --wait --timeout 45m --output-format json > "$work/status.json"
status=$(plutil -extract status raw "$work/status.json")
echo "Apple notarization $status"
[[ "$status" == Accepted ]] || exit 1
# Tickets attach to the application. Only the newly archived, stapled copy is released.
xcrun stapler staple "$app"
xcrun stapler validate "$app"
ditto -c -k --keepParent --sequesterRsrc "$app" "$work/final.zip"
ditto -x -k "$work/final.zip" "$work/check"
verified="$work/check/Steer.app"
codesign --verify --strict --deep "$verified"
xcrun stapler validate "$verified"
spctl --assess --type execute --verbose=2 "$verified"
mkdir -p "$output"
{
    echo "macOS SDK: $(xcrun --sdk macosx --show-sdk-version)"
    echo "Xcode: $(xcodebuild -version | head -1)"
    echo "Swift: $(swift --version | head -1)"
    echo "Go: $(go version)"
    echo "Signing: Developer ID Application ($APPLE_TEAM_ID), notarization Accepted, ticket verified"
} > "$output/BUILD-METADATA.txt"
install -m 0644 "$work/final.zip" "$output/steer-macos-arm64.zip"
