#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
macos_dir="$(CDPATH= cd -- "$script_dir/.." && pwd)"
configuration="${STEER_CONFIGURATION:-Release}"
derived_data="${STEER_DERIVED_DATA:-$macos_dir/Build/DerivedData}"

if [ -d "/Applications/Xcode.app/Contents/Developer" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
	export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [ "${STEER_FETCH_GEODATA:-0}" = "1" ] && [ ! -f "$macos_dir/Resources/geodata-seed/manifest.json" ]; then
	tmp_archive="$(mktemp -t steer-geodata.XXXXXX.tar.zst)"
	trap 'rm -f "$tmp_archive"' EXIT HUP INT TERM
	mkdir -p "$macos_dir/Resources/geodata-seed"
	default_geo=$(plutil -extract geo raw "$macos_dir/../go/internal/sources/defaults.json")
	curl -fsSL "${GEODATA_URL:-$default_geo}" -o "$tmp_archive"
	tar --zstd -xf "$tmp_archive" -C "$macos_dir/Resources/geodata-seed"
fi

"$script_dir/build-ne-core.sh"
if [ ! -f "$macos_dir/Steer.xcodeproj/project.pbxproj" ]; then
	python3 "$script_dir/generate-xcodeproj.py"
fi

set -- \
	-project "$macos_dir/Steer.xcodeproj" \
	-scheme Steer \
	-configuration "$configuration" \
	-derivedDataPath "$derived_data"

# Pass the same identity to the host, provider, entitlements and Info.plists.
if [ -n "${APPLE_TEAM_ID:-}" ]; then set -- "$@" DEVELOPMENT_TEAM="$APPLE_TEAM_ID"; fi
if [ -n "${APP_BUNDLE_ID:-}" ]; then set -- "$@" STEER_APP_ID="$APP_BUNDLE_ID"; fi
if [ -n "${TUNNEL_BUNDLE_ID:-}" ]; then set -- "$@" STEER_TUNNEL_ID="$TUNNEL_BUNDLE_ID"; fi
if [ -n "${APP_GROUP_ID:-}" ]; then set -- "$@" STEER_APP_GROUP="$APP_GROUP_ID"; fi
if [ -n "${HOMEBREW_TAP_REPOSITORY:-}" ]; then set -- "$@" STEER_TAP_REPO="$HOMEBREW_TAP_REPOSITORY"; fi
if [ -n "${RELEASE_REPOSITORY:-}" ]; then set -- "$@" STEER_RELEASE_REPO="$RELEASE_REPOSITORY"; fi
if [ -n "${GEODATA_URL:-}" ]; then set -- "$@" STEER_GEO_SOURCE="$GEODATA_URL"; fi
if [ -n "${NRO_URL:-}" ]; then set -- "$@" STEER_NRO_SOURCE="$NRO_URL"; fi
# CFBundleShortVersionString cannot carry a prerelease suffix; keep the full version separately.
if [ -n "${STEER_VERSION:-}" ]; then set -- "$@" STEER_FULL_VERSION="$STEER_VERSION"; fi
if [ -n "${STEER_MARKETING_VERSION:-}" ]; then
	set -- "$@" MARKETING_VERSION="$STEER_MARKETING_VERSION"
fi
if [ -n "${STEER_BUILD_NUMBER:-}" ]; then
	set -- "$@" CURRENT_PROJECT_VERSION="$STEER_BUILD_NUMBER"
fi
if [ "${STEER_UNSIGNED_BUILD:-0}" = "1" ]; then
	set -- "$@" CODE_SIGNING_ALLOWED=NO
else
	set -- "$@" -allowProvisioningUpdates
fi

xcodebuild "$@" build

built_app="$derived_data/Build/Products/$configuration/Steer.app"
geodata_src="${STEER_GEODATA_DIRECTORY:-}"
if [ -n "$geodata_src" ]; then
	if [ ! -f "$geodata_src/manifest.json" ]; then
		printf 'Invalid STEER_GEODATA_DIRECTORY (missing manifest.json): %s\n' "$geodata_src" >&2
		exit 1
	fi
elif [ -f "$macos_dir/Resources/geodata-seed/manifest.json" ]; then
	geodata_src="$macos_dir/Resources/geodata-seed"
fi

if [ -n "$geodata_src" ]; then
	rm -rf "$built_app/Contents/Resources/geodata-seed"
	mkdir -p "$built_app/Contents/Resources"
	cp -R "$geodata_src" "$built_app/Contents/Resources/geodata-seed"
fi

chmod 0755 "$built_app/Contents/Resources/uninstall-embedded-payload.sh"
printf 'Built Steer.app at %s\n' "$built_app"
