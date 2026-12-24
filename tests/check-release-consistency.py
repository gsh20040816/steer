#!/usr/bin/env python3
"""Check that versions and pins repeated across files agree."""

from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
errors = []


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def value(path: str, pattern: str) -> str:
    match = re.search(pattern, read(path), re.MULTILINE)
    if match is None:
        errors.append(f"{path}: no match for {pattern}")
        return ""
    return match.group(1)


def same(label: str, *pairs: tuple[str, str]) -> str:
    found = [(path, value(path, pattern)) for path, pattern in pairs]
    values = {found_value for _, found_value in found}
    if len(values) != 1:
        errors.append(f"{label} disagrees: {found}")
        return ""
    return next(iter(values))


release = read(".github/workflows/release.yml")
jobs = dict(re.findall(r"^  ([\w-]+):\n((?:    [^\n]*\n|\n)+)", release, re.M))
for job in ("prepare", "openwrt", "macos", "macos-fallback", "publish"):
    if "    environment: release" not in jobs.get(job, ""):
        errors.append(f"{job}: missing release environment")
if "secrets." in jobs.get("verify", "") or "    environment:" in jobs.get("verify", ""):
    errors.append("tag verification must not require signing credentials")
for job in ("macos", "macos-fallback"):
    for key in ("APPLE_TEAM_ID", "APP_BUNDLE_ID", "TUNNEL_BUNDLE_ID", "APP_GROUP_ID", "HOMEBREW_TAP_REPOSITORY"):
        if "vars." + key not in jobs.get(job, ""):
            errors.append(f"{job}: missing build variable {key}")
    for key in ("APPLE_NOTARY_KEY_BASE64", "APPLE_NOTARY_KEY_ID", "APPLE_NOTARY_ISSUER_ID"):
        if "secrets." + key not in jobs.get(job, ""):
            errors.append(f"{job}: missing notary secret reference {key}")

tap = read(".github/workflows/homebrew.yml")
for job, mode in (("tap-check", "check"), ("homebrew", "publish")):
    body = jobs.get(job, "")
    if "environment:" in body or "secrets." in body or f"dispatch-homebrew.sh {mode}" not in body:
        errors.append(f"{job}: must only dispatch the isolated Tap workflow")
for required in ("environment: homebrew", "id-token: write", "actions/create-github-app-token@",
                 "vars.HOMEBREW_APP_CLIENT_ID", "permission-contents: write",
                 "repositories: ${{ vars.HOMEBREW_TAP_REPOSITORY }}", "gh attestation verify",
                 "default: check", "steps.tap.outputs.token", "gh api installation/repositories",
                 ".total_count == 1 and .repositories[0].full_name == $tap"):
    if required not in tap:
        errors.append(f"Homebrew workflow missing {required}")
if "secrets." in tap or "private-key:" in tap or "HOMEBREW_TAP_TOKEN" in release + tap:
    errors.append("Tap must use GitHub App OIDC without a static credential")

# Third-party actions run with release secrets; tags can be moved, commits cannot.
for workflow in sorted((ROOT / ".github/workflows").glob("*.yml")):
    for line in workflow.read_text(encoding="utf-8").splitlines():
        reference = re.match(r"\s*(?:-\s*)?uses:\s*([^@\s]+)@(\S+)", line)
        if reference and not reference.group(1).startswith("./") and not re.fullmatch(r"[0-9a-f]{40}", reference.group(2)):
            errors.append(f"{workflow.name}: action not pinned to a commit: {line.strip()}")

same(
    "sing-box version",
    (".github/workflows/ci.yml", r"^\s*SING_BOX_VERSION: (\S+)"),
    (".github/workflows/geodata.yml", r"^\s*SING_BOX_VERSION: (\S+)"),
    (".github/workflows/release.yml", r"^\s*SING_BOX_VERSION: (\S+)"),
    ("go/go.mod", r"^\s*github\.com/sagernet/sing-box\s+v(\S+)"),
)
same(
    "geoview commit",
    ("go/internal/geodata/geodata.go", r'GeoViewCommit\s*=\s*"([^"]+)"'),
    (".github/workflows/geodata.yml", r"^\s*GEOVIEW_REF: (\S+)"),
)

semver = same(
    "Steer version",
    ("go/internal/necore/types.go", r'^var SteerVersion\s*=\s*"([^"]+)"'),
    ("macos/scripts/build-ne-core.sh", r'MARKETING_VERSION:-([0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.]+)?)'),
    ("macos/scripts/package-ne-zip.sh", r'STEER_VERSION:-([0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.]+)?)'),
)
if semver:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.]+)?", semver):
        errors.append(f"Steer version has invalid SemVer format: {semver!r}")
    else:
        if "-" in semver:
            base, prerelease = semver.split("-", 1)
            suffix = prerelease.replace(".", "")
            expected_marketing = base
            expected_openwrt = f"{base}_{suffix}"
            expected_arch = f"{base}{suffix}"
        else:
            expected_marketing = semver
            expected_openwrt = semver
            expected_arch = semver
        for label, path, pattern, expected in (
            ("macOS marketing version", "macos/scripts/generate-xcodeproj.py", r'^DEFAULT_VERSION\s*=\s*"([^"]+)"', expected_marketing),
            ("OpenWrt steer version", "steer/Makefile", r"^PKG_VERSION:=(\S+)", expected_openwrt),
            ("OpenWrt luci version", "luci-app-steer/Makefile", r"^PKG_VERSION:=(\S+)", expected_openwrt),
            ("Arch pkgver vs Steer version", "packaging/archlinux/steer/PKGBUILD", r"^pkgver=(\S+)", expected_arch),
        ):
            actual = value(path, pattern)
            if actual != expected:
                errors.append(f"{label} disagrees: {path} has {actual!r}, expected {expected!r} for {semver!r}")
same(
    "OpenWrt package release",
    ("steer/Makefile", r"^PKG_RELEASE:=(\S+)"),
    ("luci-app-steer/Makefile", r"^PKG_RELEASE:=(\S+)"),
)

# .SRCINFO is generated from PKGBUILD and goes stale when only one is edited.
for label, pkgbuild, srcinfo in (
    ("Arch pkgver", r"^pkgver=(\S+)", r"^\tpkgver = (\S+)"),
    ("Arch pkgrel", r"^pkgrel=(\S+)", r"^\tpkgrel = (\S+)"),
    ("Arch source commit", r"^_commit=([0-9a-f]{40})$", r"#commit=([0-9a-f]{40})$"),
):
    same(label, ("packaging/archlinux/steer/PKGBUILD", pkgbuild), ("packaging/archlinux/steer/.SRCINFO", srcinfo))

# rpcd runs as root; the LuCI bridge must only exec fixed argv, never a shell.
rpc = read("luci-app-steer/root/usr/share/rpcd/ucode/luci.steer")
for forbidden in ("/bin/sh", "sh -c", "eval("):
    if forbidden in rpc:
        errors.append(f"luci.steer must not run a shell: found {forbidden!r}")

if errors:
    print("\n".join(f"check-release-consistency: {error}" for error in errors), file=sys.stderr)
    raise SystemExit(1)
print("release consistency checks passed")
