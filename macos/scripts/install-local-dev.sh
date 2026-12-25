#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Local macOS development installer for Steer.
# - Mode A (Hot-Swap, ~5-15s, 0 ms VPN interruption): when only SteerApp Swift
#   code changed and the installed System Extension fingerprint matches, compiles
#   only SteerApp via SwiftPM, re-signs outer Steer.app preserving the exact
#   embedded .systemextension (identical version & CDHash), gracefully exits the
#   UI process via SIGUSR1 without disconnecting VPN, and atomically swaps the
#   bundle with APFS RENAME_SWAP.
# - Mode B (Full Build): when Go core, SteerTunnel, SteerShared, assets, plists,
#   or signing identity changed (or --full is passed), builds Steer.xcodeproj
#   with a non-colliding <base>.<k> build version, injects SteerLocalDevHotSwap,
#   re-signs, and updates the tunnel stamp.
set -euo pipefail

script_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
macos_dir="$(CDPATH= cd -- "$script_dir/.." && pwd)"
repo_root="$(CDPATH= cd -- "$macos_dir/.." && pwd)"
env_file="${STEER_LOCAL_DEV_ENV:-$macos_dir/.local-dev.env}"
local_dev_dir="$macos_dir/Build/LocalDev"
stamp_file="$local_dev_dir/.tunnel-stamp"
go_hash_file="$local_dev_dir/.go-src-hash"
lock_dir="$local_dev_dir/.install.lock"
installed_app="/Applications/Steer.app"
lsregister="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"

mode="auto"            # auto | hotswap | full
swift_cfg="debug"      # debug | release
force_kill=0
hotswap_timeout=120
explicit_build=""

usage() {
	cat <<'EOF'
Usage: ./macos/scripts/install-local-dev.sh [options]

Options:
  --hotswap             Require Mode A (SwiftPM hot-swap, no VPN disconnect); fail if full build is needed
  --full                Force Mode B (full Xcode build with incremented <base>.<k> build version)
  --release             Build SwiftPM binary in release configuration during Mode A
  --build <N|N.k>       Override CFBundleVersion in Mode B
  --force-kill          Stop running Steer UI with SIGTERM instead of waiting for SIGUSR1/graceful quit
  --timeout <seconds>   Seconds to wait for Steer UI exit (default: 120)
  -h, --help            Show this help

Local identity settings are read strictly (not sourced) from macos/.local-dev.env (mode 600).
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--hotswap) mode="hotswap" ;;
		--full) mode="full" ;;
		--release) swift_cfg="release" ;;
		--force-kill) force_kill=1 ;;
		--build)
			shift
			[ $# -gt 0 ] || { echo "error: --build requires a value" >&2; exit 1; }
			explicit_build="$1"
			;;
		--timeout)
			shift
			[ $# -gt 0 ] || { echo "error: --timeout requires a value" >&2; exit 1; }
			hotswap_timeout="$1"
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "error: unknown argument: $1" >&2
			usage >&2
			exit 1
			;;
	esac
	shift
done

die() {
	echo "install-local-dev: $*" >&2
	exit 1
}

mkdir -p "$local_dev_dir"

staging_dir=""
temp_ent=""
lock_acquired=0

cleanup() {
	[ -n "$temp_ent" ] && rm -f "$temp_ent" || true
	[ -n "$staging_dir" ] && [ -d "$staging_dir" ] && rm -rf "$staging_dir" || true
	[ "$lock_acquired" = "1" ] && rmdir "$lock_dir" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if ! mkdir "$lock_dir" 2>/dev/null; then
	die "another install-local-dev.sh instance is running (lock: $lock_dir)"
fi
lock_acquired=1

# Strict parser for macos/.local-dev.env (never `source` untrusted shell code).
if [ ! -f "$env_file" ]; then
	cat >&2 <<EOF
install-local-dev: missing $env_file
Create it with mode 600 (gitignored) containing:
  APPLE_TEAM_ID=<10-char team ID>
  APP_BUNDLE_ID=<your app bundle ID>
  TUNNEL_BUNDLE_ID=<your tunnel bundle ID>
  APP_GROUP_ID=<your app group ID>
  SIGN_IDENTITY=<40-char Apple Development SHA-1 fingerprint>
  STEER_GEODATA_DIRECTORY=<optional path to geodata-seed dir>
EOF
	exit 1
fi

env_perm="$(stat -f %Lp "$env_file")"
if [ "$env_perm" != "600" ]; then
	die "$env_file must have permissions 600 (currently $env_perm); run: chmod 600 '$env_file'"
fi

APPLE_TEAM_ID=""
APP_BUNDLE_ID=""
TUNNEL_BUNDLE_ID=""
APP_GROUP_ID=""
SIGN_IDENTITY=""
HOMEBREW_TAP_REPOSITORY="steer-org/homebrew-tap"
RELEASE_REPOSITORY="steer-org/steer"
STEER_MARKETING_VERSION=""
STEER_VERSION=""
STEER_GEODATA_DIRECTORY=""
GEODATA_URL=""
NRO_URL=""
STEER_DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
	line="${raw_line%$'\r'}"
	case "$line" in
		""|\#*) continue ;;
	esac
	if [[ ! "$line" =~ ^([A-Z_][A-Z0-9_]*)=([A-Za-z0-9._:@/+~-]*)$ ]]; then
		die "invalid line in $env_file (strict KEY=VALUE without quotes or shell metacharacters): $line"
	fi
	key="${BASH_REMATCH[1]}"
	val="${BASH_REMATCH[2]}"
	case "$key" in
		APPLE_TEAM_ID) APPLE_TEAM_ID="$val" ;;
		APP_BUNDLE_ID) APP_BUNDLE_ID="$val" ;;
		TUNNEL_BUNDLE_ID) TUNNEL_BUNDLE_ID="$val" ;;
		APP_GROUP_ID) APP_GROUP_ID="$val" ;;
		SIGN_IDENTITY) SIGN_IDENTITY="$val" ;;
		HOMEBREW_TAP_REPOSITORY) HOMEBREW_TAP_REPOSITORY="$val" ;;
		RELEASE_REPOSITORY) RELEASE_REPOSITORY="$val" ;;
		STEER_MARKETING_VERSION) STEER_MARKETING_VERSION="$val" ;;
		STEER_VERSION) STEER_VERSION="$val" ;;
		STEER_GEODATA_DIRECTORY) STEER_GEODATA_DIRECTORY="$val" ;;
		GEODATA_URL) GEODATA_URL="$val" ;;
		NRO_URL) NRO_URL="$val" ;;
		STEER_DEVELOPER_DIR) STEER_DEVELOPER_DIR="$val" ;;
		*) die "unsupported key in $env_file: $key" ;;
	esac
done < "$env_file"

[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die "APPLE_TEAM_ID must be a 10-character Apple Team ID"
[[ "$APP_BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "invalid APP_BUNDLE_ID: $APP_BUNDLE_ID"
[[ "$TUNNEL_BUNDLE_ID" == "$APP_BUNDLE_ID."* ]] || die "TUNNEL_BUNDLE_ID must start with $APP_BUNDLE_ID."
[[ "$APP_GROUP_ID" =~ ^[A-Za-z0-9.-]+$ ]] || die "invalid APP_GROUP_ID: $APP_GROUP_ID"
[[ "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]] || die "SIGN_IDENTITY must be a 40-char hex SHA-1 certificate fingerprint"
[ -d "$STEER_DEVELOPER_DIR" ] || die "missing DEVELOPER_DIR: $STEER_DEVELOPER_DIR"

if [ -z "$STEER_MARKETING_VERSION" ]; then
	STEER_MARKETING_VERSION="$(awk -F'"' '/^DEFAULT_VERSION = / && !found {print $2; found=1}' "$script_dir/generate-xcodeproj.py")"
fi
if [ -z "$STEER_VERSION" ]; then
	# Pin STEER_VERSION explicitly so build-ne-core.sh and Xcode build phases always
	# produce the exact same .build-stamp and never double-build libsteerne.a.
	STEER_VERSION="$STEER_MARKETING_VERSION"
fi

export DEVELOPER_DIR="$STEER_DEVELOPER_DIR"
export STEER_VERSION
export STEER_MARKETING_VERSION
export MARKETING_VERSION="$STEER_MARKETING_VERSION"

sdk_build="$(xcrun --sdk macosx --show-sdk-build-version)"
xcode_ver="$(xcodebuild -version | tr '\n' ' ')"
go_ver="$(go version)"
ext_rel_path="Contents/Library/SystemExtensions/${TUNNEL_BUNDLE_ID}.systemextension"

compute_go_source_hash() {
	/usr/bin/python3 -I - "$repo_root" "$go_ver" "$STEER_VERSION" <<'PY'
import hashlib, os, subprocess, sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
go_root = repo / "go"
h = hashlib.sha256()
h.update(sys.argv[2].encode())
h.update(b"\0")
h.update(sys.argv[3].encode())
h.update(b"\0")

out = subprocess.check_output(
    [
        "go", "list", "-deps",
        "-tags", "with_clash_api,with_gvisor,with_naive_outbound,with_quic,with_utls,with_wireguard,badlinkname,tfogo_checklinkname0",
        "-f", "{{.Dir}}",
        "./cmd/steer-ne",
    ],
    cwd=go_root,
    env={**os.environ, "CGO_ENABLED": "1", "GOOS": "darwin", "GOARCH": "arm64"},
    text=True,
)
dirs = sorted({Path(p.strip()).resolve() for p in out.splitlines() if p.strip()})
files = []
for d in dirs:
    try:
        d.relative_to(go_root)
    except ValueError:
        continue
    for entry in sorted(d.iterdir()):
        if entry.is_file() and (
            entry.suffix in (".go", ".c", ".h", ".s", ".gz", ".json", ".txt")
            or entry.name in ("go.mod", "go.sum")
        ):
            files.append(entry)

for extra in (
    go_root / "go.mod",
    go_root / "go.sum",
    repo / "macos/scripts/build-ne-core.sh",
):
    if extra.is_file():
        files.append(extra)

seen = set()
for f in sorted(files):
    if f in seen:
        continue
    seen.add(f)
    rel = str(f.relative_to(repo))
    h.update(rel.encode())
    h.update(b"\0")
    h.update(f.read_bytes())
    h.update(b"\0")

print(h.hexdigest())
PY
}

ensure_go_core() {
	local src_hash lib_path lib_hash expected prev=""
	lib_path="$macos_dir/Build/SteerNECore/libsteerne.a"
	src_hash="$(compute_go_source_hash)"
	[ -f "$go_hash_file" ] && prev="$(cat "$go_hash_file")"
	lib_hash=""
	[ -f "$lib_path" ] && lib_hash="$(shasum -a 256 "$lib_path" | awk '{print $1}')"
	expected="${src_hash}|${lib_hash}"
	if [ ! -f "$lib_path" ] || [ -z "$lib_hash" ] || [ "$expected" != "$prev" ]; then
		echo "[core] Go core inputs or archive changed; rebuilding libsteerne.a..."
		STEER_FORCE_REBUILD=1 "$script_dir/build-ne-core.sh"
		lib_hash="$(shasum -a 256 "$lib_path" | awk '{print $1}')"
		printf '%s|%s\n' "$src_hash" "$lib_hash" > "$go_hash_file"
	else
		"$script_dir/build-ne-core.sh"
	fi
}

compute_bundle_fingerprint() {
	/usr/bin/python3 -I - "$repo_root" \
		"$APPLE_TEAM_ID" "$APP_BUNDLE_ID" "$TUNNEL_BUNDLE_ID" "$APP_GROUP_ID" \
		"$SIGN_IDENTITY" "$STEER_VERSION" "$STEER_MARKETING_VERSION" \
		"$GEODATA_URL" "$NRO_URL" "$xcode_ver" "$go_ver" "$sdk_build" <<'PY'
import hashlib, sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
h = hashlib.sha256()
for item in sys.argv[2:]:
    h.update(item.encode())
    h.update(b"\0")

targets = [
    repo / "macos/Build/SteerNECore/libsteerne.a",
    repo / "macos/Build/SteerNECore/libsteerne.h",
    repo / "macos/Build/SteerNECore/.build-stamp",
    repo / "macos/SteerApp/Info.plist",
    repo / "macos/SteerApp/SteerApp.entitlements",
    repo / "macos/Package.swift",
    repo / "macos/scripts/generate-xcodeproj.py",
    repo / "macos/scripts/build-ne-core.sh",
]
dirs = [
    repo / "macos/SteerTunnel",
    repo / "macos/SteerShared",
    repo / "macos/SteerApp/Assets.xcassets",
]

files = [p for p in targets if p.is_file()]
for d in dirs:
    if d.is_dir():
        for p in sorted(d.rglob("*")):
            if p.is_file() and p.name != ".DS_Store":
                files.append(p)

seen = set()
for f in sorted(files):
    if f in seen:
        continue
    seen.add(f)
    h.update(str(f.relative_to(repo)).encode())
    h.update(b"\0")
    h.update(f.read_bytes())
    h.update(b"\0")

print(h.hexdigest())
PY
}

plist_get() {
	plutil -extract "$2" raw "$1" 2>/dev/null || true
}

read_cdhash() {
	codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/ && !found {print $2; found=1}'
}

read_dr() {
	codesign -d -r- "$1" 2>&1 | awk '/^designated => / && !found {print; found=1}'
}

verify_profile_matches_identity() {
	local app_path="$1"
	local profile="$app_path/Contents/embedded.provisionprofile"
	[ -f "$profile" ] || die "missing embedded.provisionprofile in $app_path"
	/usr/bin/python3 -I - "$profile" "$SIGN_IDENTITY" <<'PY'
import datetime, hashlib, plistlib, subprocess, sys

profile_path, want_sha1 = sys.argv[1], sys.argv[2].lower()
raw_xml = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", profile_path])
plist = plistlib.loads(raw_xml)

exp = plist.get("ExpirationDate")
now = datetime.datetime.now(datetime.timezone.utc)
if isinstance(exp, datetime.datetime):
    if exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    if exp <= now:
        sys.exit(f"embedded.provisionprofile expired at {exp.isoformat()}")

certs = plist.get("DeveloperCertificates") or []
hashes = [hashlib.sha1(c).hexdigest().lower() for c in certs]
if want_sha1 not in hashes:
    sys.exit(f"SIGN_IDENTITY {want_sha1} is not authorized by embedded.provisionprofile")
PY
}

verify_team_ids() {
	local app_path="$1"
	local app_team ext_team
	app_team="$(plist_get "$app_path/Contents/Info.plist" SteerTeamIdentifier)"
	ext_team="$(plist_get "$app_path/$ext_rel_path/Contents/Info.plist" SteerTeamIdentifier)"
	[[ "$app_team" =~ ^[A-Z0-9]{10}$ ]] || die "invalid SteerTeamIdentifier in App Info.plist: '$app_team'"
	[[ "$ext_team" =~ ^[A-Z0-9]{10}$ ]] || die "invalid SteerTeamIdentifier in Tunnel Info.plist: '$ext_team'"
	[ "$app_team" = "$APPLE_TEAM_ID" ] || die "App SteerTeamIdentifier ($app_team) != APPLE_TEAM_ID ($APPLE_TEAM_ID)"
	[ "$ext_team" = "$APPLE_TEAM_ID" ] || die "Tunnel SteerTeamIdentifier ($ext_team) != APPLE_TEAM_ID ($APPLE_TEAM_ID)"
}

extract_entitlements() {
	local app_path="$1"
	local out_plist="$2"
	codesign -d --entitlements - --xml "$app_path" > "$out_plist" 2>/dev/null
	if grep -q '\$(' "$out_plist"; then
		die "extracted entitlements contain unexpanded build settings"
	fi
	if ! grep -q "com.apple.application-identifier" "$out_plist"; then
		die "extracted entitlements missing com.apple.application-identifier"
	fi
	if ! grep -q "$APP_GROUP_ID" "$out_plist"; then
		die "extracted entitlements missing expected App Group ($APP_GROUP_ID)"
	fi
}

atomic_swap_apps() {
	local path_a="$1"
	local path_b="$2"
	/usr/bin/python3 -I - "$path_a" "$path_b" <<'PY'
import ctypes, os, sys
a, b = sys.argv[1].encode(), sys.argv[2].encode()
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
RENAME_SWAP = 0x00000002
rc = libc.renamex_np(a, b, RENAME_SWAP)
if rc != 0:
    err = ctypes.get_errno()
    raise OSError(err, os.strerror(err))
PY
}

find_installed_app_pid() {
	(pgrep -f '^/Applications/Steer\.app/Contents/MacOS/Steer$' || true) | awk 'NR==1 {print}'
}

find_active_tunnel_pid() {
	(pgrep -f "/${TUNNEL_BUNDLE_ID}\.systemextension/Contents/MacOS/" || true) | awk 'NR==1 {print}'
}

find_active_tunnel_version() {
	/usr/bin/python3 -I - "$TUNNEL_BUNDLE_ID" <<'PY'
import re, subprocess, sys
tun_id = sys.argv[1]
try:
    out = subprocess.check_output(["systemextensionsctl", "list"], text=True, stderr=subprocess.DEVNULL)
except Exception:
    sys.exit(0)
pat = re.compile(rf"(?:^|\s){re.escape(tun_id)}\s+\([^/]+/([^)]+)\)")
for line in out.splitlines():
    if "[activated enabled]" in line:
        m = pat.search(line)
        if m:
            print(m.group(1))
            break
PY
}

wait_lsappinfo_clear() {
	local i
	for i in $(seq 1 40); do
		if ! lsappinfo find "bundleid=$APP_BUNDLE_ID" 2>/dev/null | grep -q "ASN:"; then
			return 0
		fi
		sleep 0.25
	done
	echo "warning: LaunchServices still reports $APP_BUNDLE_ID after 10s; continuing cautiously" >&2
	return 0
}

compute_or_validate_dev_build() {
	local explicit="${1:-}"
	/usr/bin/python3 -I - "$installed_app" "$TUNNEL_BUNDLE_ID" "$explicit" <<'PY'
import plistlib, re, subprocess, sys
from pathlib import Path

app = Path(sys.argv[1])
tun_id = sys.argv[2]
explicit = sys.argv[3]
candidates = []

def add_ver(v):
    if v and re.match(r"^[0-9]+(\.[0-9]+)*$", v):
        candidates.append(v)

if (app / "Contents/Info.plist").is_file():
    with open(app / "Contents/Info.plist", "rb") as f:
        add_ver(str(plistlib.load(f).get("CFBundleVersion", "")))

ext_plist = app / f"Contents/Library/SystemExtensions/{tun_id}.systemextension/Contents/Info.plist"
if ext_plist.is_file():
    with open(ext_plist, "rb") as f:
        add_ver(str(plistlib.load(f).get("CFBundleVersion", "")))

pat = re.compile(rf"(?:^|\s){re.escape(tun_id)}\s+\([^/]+/([^)]+)\)")
try:
    out = subprocess.check_output(["systemextensionsctl", "list"], text=True, stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        if "[activated enabled]" in line:
            m = pat.search(line)
            if m:
                add_ver(m.group(1))
except Exception:
    pass

def key(v):
    return tuple(int(x) for x in v.split("."))

if explicit:
    if not re.match(r"^[1-9][0-9]*(\.[1-9][0-9]*)?$", explicit):
        sys.exit(f"invalid --build version: {explicit}")
    if candidates:
        highest = max(candidates, key=key)
        if key(explicit) <= key(highest):
            sys.exit(f"--build {explicit} must be strictly greater than installed/active version {highest}")
    print(explicit)
    sys.exit(0)

if not candidates:
    print("13.1")
    sys.exit(0)

highest = max(candidates, key=key)
parts = [int(x) for x in highest.split(".")]
if len(parts) == 1:
    print(f"{parts[0]}.1")
else:
    print(f"{parts[0]}.{parts[1] + 1}")
PY
}

read_stamp_field() {
	awk -F= -v k="$1" '$1 == k && !found {print $2; found=1}' "$stamp_file" 2>/dev/null || true
}

# Step 1: Ensure Go static core is fresh and compute bundle fingerprint.
ensure_go_core
current_fp="$(compute_bundle_fingerprint)"

# Step 2: Decide Mode A (hot-swap) vs Mode B (full Xcode build).
hotswap_block_reason=""
if [ "$mode" = "full" ]; then
	hotswap_block_reason="--full requested"
elif [ ! -d "$installed_app" ]; then
	hotswap_block_reason="$installed_app does not exist"
elif [ ! -w "$installed_app" ]; then
	hotswap_block_reason="$installed_app is not writable by current user"
elif [ ! -f "$stamp_file" ]; then
	hotswap_block_reason="no local dev stamp yet (first run or switched from Homebrew release)"
elif ! codesign --verify --deep --strict "$installed_app" 2>/dev/null; then
	hotswap_block_reason="existing $installed_app failed strict codesign verification"
else
	stamp_fp="$(read_stamp_field fingerprint)"
	stamp_build="$(read_stamp_field build_version)"
	stamp_cdhash="$(read_stamp_field ext_cdhash)"
	app_build="$(plist_get "$installed_app/Contents/Info.plist" CFBundleVersion)"
	ext_build="$(plist_get "$installed_app/$ext_rel_path/Contents/Info.plist" CFBundleVersion)"
	app_sdk="$(plist_get "$installed_app/Contents/Info.plist" DTSDKBuild)"
	hotswap_flag="$(plist_get "$installed_app/Contents/Info.plist" SteerLocalDevHotSwap)"
	installed_cdhash="$(read_cdhash "$installed_app/$ext_rel_path")"
	active_ext_build="$(find_active_tunnel_version)"

	if [ "$stamp_fp" != "$current_fp" ]; then
		hotswap_block_reason="tunnel/core/shared/plist/asset fingerprint changed"
	elif [ "$hotswap_flag" != "true" ] && [ "$hotswap_flag" != "1" ] && [ "$hotswap_flag" != "YES" ]; then
		hotswap_block_reason="installed app lacks SteerLocalDevHotSwap flag (likely release build)"
	elif [ -z "$app_build" ] || [ "$app_build" != "$ext_build" ] || [ "$app_build" != "$stamp_build" ]; then
		hotswap_block_reason="version mismatch (app=$app_build ext=$ext_build stamp=$stamp_build)"
	elif [ -z "$installed_cdhash" ] || [ "$installed_cdhash" != "$stamp_cdhash" ]; then
		hotswap_block_reason="embedded extension CDHash differs from stamp"
	elif [ "$app_sdk" != "$sdk_build" ]; then
		hotswap_block_reason="SDK build drift (installed=$app_sdk current=$sdk_build)"
	elif [ -n "$active_ext_build" ] && [ "$active_ext_build" != "$stamp_build" ]; then
		hotswap_block_reason="active system extension ($active_ext_build) != installed stamp ($stamp_build)"
	fi
fi

if [ "$mode" = "hotswap" ] && [ -n "$hotswap_block_reason" ]; then
	die "--hotswap requested but unavailable: $hotswap_block_reason"
fi

if [ -z "$hotswap_block_reason" ]; then
	echo "=== Mode A: SwiftPM Zero-Downtime Hot-Swap (build $stamp_build, config=$swift_cfg) ==="

	# Capture pre-swap runtime telemetry for post-swap assertion.
	pre_tunnel_pid="$(find_active_tunnel_pid)"
	pre_vpn_status="$( (scutil --nc status Steer 2>/dev/null || true) | awk 'NR==1 {print}' )"

	bin_dir="$(cd "$macos_dir" && DEVELOPER_DIR="$DEVELOPER_DIR" swift build --disable-sandbox -c "$swift_cfg" --product SteerApp --show-bin-path)"
	# Force relink so SteerApp always binds against the exact libsteerne.a verified above.
	rm -f "$bin_dir/SteerApp"
	(cd "$macos_dir" && DEVELOPER_DIR="$DEVELOPER_DIR" swift build --disable-sandbox -c "$swift_cfg" --product SteerApp)
	built_bin="$bin_dir/SteerApp"
	[ -x "$built_bin" ] || die "SwiftPM did not produce executable at $built_bin"

	# Guard against TOCTOU edits to tunnel/shared/core files during swift build.
	if [ "$(compute_bundle_fingerprint)" != "$current_fp" ]; then
		die "fingerprinted tunnel/core/shared inputs changed during build; aborting hot-swap"
	fi

	# Assert zero non-system dylib links (Hardened Runtime safety).
	bad_libs="$(otool -L "$built_bin" | tail -n +2 | grep -vE '^[[:space:]]+(/System/|/usr/lib/)' || true)"
	if [ -n "$bad_libs" ]; then
		printf 'install-local-dev: SteerApp links non-system dynamic libraries:\n%s\n' "$bad_libs" >&2
		exit 1
	fi

	# Verify same APFS volume for atomic RENAME_SWAP.
	apps_parent="$(dirname "$installed_app")"
	staging_dir="$(mktemp -d "$apps_parent/.steer-hotswap.XXXXXX")"
	[ "$(stat -f %d "$staging_dir")" = "$(stat -f %d "$installed_app")" ] || die "staging dir is not on same volume as $installed_app"
	staging_app="$staging_dir/Steer.app"
	cp -cR "$installed_app" "$staging_app"

	# Replace executable and updated shell resources while keeping .systemextension untouched.
	cp "$built_bin" "$staging_app/Contents/MacOS/Steer"
	chmod 0755 "$staging_app/Contents/MacOS/Steer"
	cp "$script_dir/update-steer.command" "$staging_app/Contents/Resources/update-steer.command"
	cp "$script_dir/uninstall-embedded-payload.sh" "$staging_app/Contents/Resources/uninstall-embedded-payload.sh"
	chmod 0755 "$staging_app/Contents/Resources/update-steer.command" "$staging_app/Contents/Resources/uninstall-embedded-payload.sh"
	xattr -dr com.apple.quarantine "$staging_app" 2>/dev/null || true

	temp_ent="$(mktemp -t steer-dev-ent.XXXXXX.plist)"
	extract_entitlements "$installed_app" "$temp_ent"
	before_dr="$(read_dr "$installed_app")"
	[ -n "$before_dr" ] || die "failed to read Designated Requirement from $installed_app"

	# Re-sign ONLY outer app bundle (never --deep).
	codesign --force --sign "$SIGN_IDENTITY" -o runtime \
		--entitlements "$temp_ent" --timestamp=none --generate-entitlement-der \
		"$staging_app"

	# 3-way identity check + strict verification BEFORE touching /Applications/Steer.app.
	codesign --verify -R="anchor apple generic and identifier \"$APP_BUNDLE_ID\" and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\"" "$staging_app"
	after_dr="$(read_dr "$staging_app")"
	if [ "$after_dr" != "$before_dr" ]; then
		printf 'install-local-dev: Designated Requirement changed across re-sign!\n  before: %s\n  after:  %s\n' "$before_dr" "$after_dr" >&2
		exit 1
	fi
	verify_profile_matches_identity "$staging_app"
	verify_team_ids "$staging_app"
	codesign --verify --deep --strict "$staging_app"
	[ "$(read_cdhash "$staging_app/$ext_rel_path")" = "$stamp_cdhash" ] || die "embedded extension CDHash changed unexpectedly in staging"

	# Gracefully stop ONLY the UI process, keeping sing-box / VPN intact.
	app_pid="$(find_installed_app_pid)"
	if [ -n "$app_pid" ]; then
		if [ "$force_kill" = "1" ]; then
			echo "[swap] stopping Steer UI (pid $app_pid) with SIGTERM..."
			kill -TERM "$app_pid" 2>/dev/null || true
		else
			echo "[swap] requesting Steer UI (pid $app_pid) hot-swap exit (SIGUSR1, keeping VPN alive)..."
			kill -USR1 "$app_pid" 2>/dev/null || true
		fi
		elapsed=0
		max_ticks=$((hotswap_timeout * 4))
		while kill -0 "$app_pid" 2>/dev/null; do
			if [ "$elapsed" -ge "$max_ticks" ]; then
				die "timed out (${hotswap_timeout}s) waiting for Steer UI (pid $app_pid) to exit; /Applications/Steer.app left untouched"
			fi
			sleep 0.25
			elapsed=$((elapsed + 1))
			# Re-send SIGUSR1 every ~2s in case app was momentarily busy during startup.
			if [ "$force_kill" != "1" ] && [ $((elapsed % 8)) -eq 0 ]; then
				kill -USR1 "$app_pid" 2>/dev/null || true
			fi
		done
		wait_lsappinfo_clear
	fi

	# Atomic APFS swap (old app moves to $staging_app as instant rollback).
	atomic_swap_apps "$staging_app" "$installed_app"
	if ! codesign --verify --deep --strict "$installed_app"; then
		echo "install-local-dev: post-swap verification failed; rolling back!" >&2
		atomic_swap_apps "$staging_app" "$installed_app" || true
		open "$installed_app" 2>/dev/null || true
		exit 1
	fi

	open "$installed_app"
	sleep 1

	# Post-swap runtime verification.
	post_tunnel_pid="$(find_active_tunnel_pid)"
	post_vpn_status="$( (scutil --nc status Steer 2>/dev/null || true) | awk 'NR==1 {print}' )"
	if [ -n "$pre_tunnel_pid" ] && [ "$pre_tunnel_pid" != "$post_tunnel_pid" ]; then
		echo "warning: SteerTunnel PID changed ($pre_tunnel_pid -> ${post_tunnel_pid:-none})" >&2
	fi
	if [ "$pre_vpn_status" = "Connected" ] && [ "$post_vpn_status" != "Connected" ]; then
		echo "warning: VPN status changed during hot-swap ($pre_vpn_status -> ${post_vpn_status:-unknown})" >&2
	fi
	echo "Hot-swap complete (build $stamp_build, tunnel_pid=${post_tunnel_pid:-idle}, vpn=${post_vpn_status:-Disconnected})."
	exit 0
fi

echo "=== Mode B: Full Xcode Build ($hotswap_block_reason) ==="

pre_vpn_status="$( (scutil --nc status Steer 2>/dev/null || true) | awk 'NR==1 {print}' )"
next_build="$(compute_or_validate_dev_build "$explicit_build")"
[[ "$next_build" =~ ^[1-9][0-9]*(\.[1-9][0-9]*)?$ ]] || die "invalid computed build version: $next_build"
echo "[full] next local build version: $next_build (pre_vpn=$pre_vpn_status)"

# Always regenerate deterministic Xcode project so newly added Swift files are included.
python3 "$script_dir/generate-xcodeproj.py"

STEER_ALLOW_VPN_INTERRUPTION=YES \
STEER_BUILD_NUMBER="$next_build" \
STEER_VERSION="$STEER_VERSION" \
STEER_MARKETING_VERSION="$STEER_MARKETING_VERSION" \
APPLE_TEAM_ID="$APPLE_TEAM_ID" \
APP_BUNDLE_ID="$APP_BUNDLE_ID" \
TUNNEL_BUNDLE_ID="$TUNNEL_BUNDLE_ID" \
APP_GROUP_ID="$APP_GROUP_ID" \
HOMEBREW_TAP_REPOSITORY="$HOMEBREW_TAP_REPOSITORY" \
RELEASE_REPOSITORY="$RELEASE_REPOSITORY" \
STEER_GEODATA_DIRECTORY="$STEER_GEODATA_DIRECTORY" \
GEODATA_URL="$GEODATA_URL" \
NRO_URL="$NRO_URL" \
"$script_dir/build-ne-app.sh"

built_app="$macos_dir/Build/DerivedData/Build/Products/Release/Steer.app"
[ -d "$built_app" ] || die "build-ne-app.sh did not produce $built_app"

# Unregister DerivedData build so LaunchServices does not resolve bundle ID there.
"$lsregister" -u "$built_app" 2>/dev/null || true

apps_parent="$(dirname "$installed_app")"
staging_dir="$(mktemp -d "$apps_parent/.steer-full.XXXXXX")"
staging_app="$staging_dir/Steer.app"
cp -cR "$built_app" "$staging_app" 2>/dev/null || ditto "$built_app" "$staging_app"
rm -rf "$staging_app/Contents/PlugIns"

# Enable local-dev SIGUSR1 hot-swap flag ONLY in local dev builds (never in release CI).
/usr/libexec/PlistBuddy -c "Delete :SteerLocalDevHotSwap" "$staging_app/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :SteerLocalDevHotSwap bool true" "$staging_app/Contents/Info.plist"
xattr -dr com.apple.quarantine "$staging_app" 2>/dev/null || true

temp_ent="$(mktemp -t steer-dev-ent.XXXXXX.plist)"
extract_entitlements "$built_app" "$temp_ent"
codesign --force --sign "$SIGN_IDENTITY" -o runtime \
	--entitlements "$temp_ent" --timestamp=none --generate-entitlement-der \
	"$staging_app"

verify_profile_matches_identity "$staging_app"
verify_team_ids "$staging_app"
codesign --verify --deep --strict "$staging_app"

# Gracefully terminate existing /Applications/Steer.app before replacing.
app_pid="$(find_installed_app_pid)"
if [ -n "$app_pid" ]; then
	if [ "$force_kill" = "1" ]; then
		kill -TERM "$app_pid" 2>/dev/null || true
	else
		echo "[full] requesting existing Steer (pid $app_pid) to quit cleanly..."
		osascript -l JavaScript -e 'function run(argv){ObjC.import("AppKit"); const apps=$.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[0]); for(let i=0;i<apps.count;i++) apps.objectAtIndex(i).terminate}' "$APP_BUNDLE_ID" 2>/dev/null || true
	fi
	elapsed=0
	max_ticks=$((hotswap_timeout * 4))
	while kill -0 "$app_pid" 2>/dev/null; do
		if [ "$elapsed" -ge "$max_ticks" ]; then
			die "timed out (${hotswap_timeout}s) waiting for Steer (pid $app_pid) to quit"
		fi
		sleep 0.25
		elapsed=$((elapsed + 1))
	done
	wait_lsappinfo_clear
fi

if [ -d "$installed_app" ]; then
	atomic_swap_apps "$staging_app" "$installed_app"
else
	mv "$staging_app" "$installed_app"
fi

if ! codesign --verify --deep --strict "$installed_app"; then
	if [ -d "$staging_app" ]; then
		atomic_swap_apps "$staging_app" "$installed_app" || true
		open "$installed_app" 2>/dev/null || true
	fi
	die "installed $installed_app failed codesign verification"
fi

new_cdhash="$(read_cdhash "$installed_app/$ext_rel_path")"
[ -n "$new_cdhash" ] || die "failed to read CDHash from installed extension"
new_mach="$(plist_get "$installed_app/$ext_rel_path/Contents/Info.plist" NetworkExtension.NEMachServiceName)"
# Record the pre-build fingerprint (current_fp) to prevent TOCTOU drift if files were
# edited while xcodebuild was running.
cat > "$stamp_file" <<EOF
fingerprint=$current_fp
build_version=$next_build
ext_cdhash=$new_cdhash
short_version=$STEER_MARKETING_VERSION
sdk_build=$sdk_build
EOF

open "$installed_app"
echo "Full local dev install complete (build $next_build, mach=$new_mach)."
if [ "$pre_vpn_status" = "Connected" ]; then
	echo "Note: VPN was connected prior to full rebuild; toggle Steer ON to activate build $next_build."
fi
