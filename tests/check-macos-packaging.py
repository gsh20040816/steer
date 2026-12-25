#!/usr/bin/env python3
"""Run the installers' plist quarantine cleanup against real extended attributes."""

from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
INSTALLER = (ROOT / "macos/scripts/install-embedded-payload.sh").read_text(encoding="utf-8")
SOURCE_INSTALLER = (ROOT / "macos/scripts/install-launchdaemon.sh").read_text(encoding="utf-8")


def fail(message: str) -> None:
    print(f"check-macos-packaging: {message}", file=sys.stderr)
    raise SystemExit(1)


# Exercise the actual installer cleanup against real macOS extended attributes.
# Temporary service definitions never get registered with launchd or need root.
for name, script, runtime_variable in (
    ("embedded", INSTALLER, "runtime_plist_path"),
    ("source", SOURCE_INSTALLER, "plist_path"),
):
    cleanup = re.search(r"^for installed_plist in [^\n]+; do\n.*?^done$", script, re.M | re.S)
    if cleanup is None or "com.apple.quarantine" not in cleanup.group():
        fail(f"{name} installer must handle quarantined service definitions")
    if cleanup.end() > script.index("launchctl bootstrap"):
        fail(f"{name} installer must clean plist quarantine before bootstrap")
    if name == "embedded" and cleanup.start() < script.index("/usr/bin/codesign --verify"):
        fail("embedded installer must verify the App before removing plist quarantine")
    if sys.platform != "darwin":
        continue
    with tempfile.TemporaryDirectory(prefix="steer quarantine test ") as directory:
        root = Path(directory)
        environment = os.environ.copy()
        files = []
        for index, variable in enumerate((runtime_variable, "control_plist_path", "subscription_plist_path")):
            source = root / f"payload-{index}.plist"
            source.write_bytes((ROOT / "macos/launchd/com.steer.steer.plist").read_bytes())
            subprocess.run(["/usr/bin/xattr", "-w", "com.steer.packaging-test", "preserve", str(source)], check=True)
            if index != 1:  # A mixed install also covers files without quarantine.
                subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", "0081;00000000;SteerTest;", str(source)], check=True)
            destination = root / f"installed-{index}.plist"
            subprocess.run(["/usr/bin/install", "-m", "0644", str(source), str(destination)], check=True)
            environment[variable] = str(destination)
            files.append((source, destination))
        for _ in range(2):  # Repair is idempotent.
            subprocess.run(["/bin/sh", "-eu"], input=cleanup.group(), text=True, env=environment, check=True)
            for index, (source, destination) in enumerate(files):
                attributes = subprocess.check_output(["/usr/bin/xattr", str(destination)], text=True).splitlines()
                if "com.apple.quarantine" in attributes:
                    fail(f"{name} installer left a service definition quarantined")
                if destination.read_bytes() != source.read_bytes():
                    fail(f"{name} installer changed plist contents")
                metadata = subprocess.check_output(["/usr/bin/xattr", "-p", "com.steer.packaging-test", str(destination)], text=True).strip()
                if metadata != "preserve":
                    fail(f"{name} installer removed unrelated metadata")
                source_attributes = subprocess.check_output(["/usr/bin/xattr", str(source)], text=True).splitlines()
                if index != 1 and "com.apple.quarantine" not in source_attributes:
                    fail(f"{name} installer modified the source payload")
        files[0][1].unlink()
        result = subprocess.run(["/bin/sh", "-eu"], input=cleanup.group(), text=True,
                                env=environment, capture_output=True)
        if result.returncode == 0:
            fail(f"{name} installer ignored a plist metadata read failure")

UNINSTALLER = (ROOT / "macos/scripts/uninstall-embedded-payload.sh").read_text(encoding="utf-8")
bundle_resolution = re.search(r'^script_dir=.*?^app_bundle=[^\n]+$', UNINSTALLER, re.M | re.S)
if bundle_resolution is None:
    fail("uninstaller must resolve app_bundle from script location")
with tempfile.TemporaryDirectory(prefix="steer uninstall bundle test ") as directory:
    app = Path(directory).resolve() / "Steer.app"
    for relative_script in (
        "Contents/Resources/uninstall-embedded-payload.sh",
        "Contents/Resources/payload/uninstall-embedded-payload.sh",
    ):
        script_path = app / relative_script
        script_path.parent.mkdir(parents=True, exist_ok=True)
        script_path.write_text("#!/bin/sh\n", encoding="utf-8")
        resolved = subprocess.check_output(
            ["/bin/sh", "-eu", "-c", bundle_resolution.group() + '\nprintf "%s" "$app_bundle"', str(script_path)],
            text=True,
        )
        if Path(resolved).resolve() != app:
            fail(f"uninstaller resolved {relative_script} to {resolved!r}, expected {str(app)!r}")

PROVIDER = (ROOT / "macos/SteerTunnel/PacketTunnelProvider.swift").read_text(encoding="utf-8")
handle_match = re.search(r"override func handleAppMessage\([\s\S]*?\n    \}", PROVIDER)
if handle_match is None:
    fail("PacketTunnelProvider.swift missing handleAppMessage implementation")
handle_body = handle_match.group()

async_list_match = re.search(r"if\s+\[([^\]]+)\]\.contains\(request\.operation\)", handle_body)
sync_list_match = re.search(r"guard\s+\[([^\]]+)\]\s*\.contains\(request\.operation\)", handle_body)
if async_list_match is None or sync_list_match is None:
    fail("PacketTunnelProvider.swift handleAppMessage missing expected operation allowlists")
provider_ops = set(re.findall(r'"([^"]+)"', async_list_match.group(1)))
provider_ops.update(re.findall(r'"([^"]+)"', sync_list_match.group(1)))
if 'request.operation == "reload"' in handle_body:
    provider_ops.add("reload")

# Extract every operation actually dispatched to the running provider via sendMessage(... over: session)
# in NEBackendClient.swift and verify the provider allowlist covers every one of them.
NE_CLIENT = (ROOT / "macos/SteerApp/NEBackendClient.swift").read_text(encoding="utf-8")
session_ops = set()
# Inline calls: sendMessage(NEOperationRequest(operation: "status", ...), over: session)
session_ops.update(
    re.findall(r'sendMessage\(\s*NEOperationRequest\(operation:\s*"([^"]+)"[^)]*\)\s*,\s*over:\s*\w+', NE_CLIENT)
)
# Variable calls: track the most recent assignment to <var> before each sendMessage(<var>, over: ...)
for func_block in re.split(r"\n(?=\s*(?:private |static |fileprivate )?func )", NE_CLIENT):
    var_ops = {}
    for line in func_block.splitlines():
        assign = re.search(r'(?:let|var)\s+(\w+)\s*=\s*NEOperationRequest\(operation:\s*"([^"]+)"', line)
        if assign:
            var_ops[assign.group(1)] = assign.group(2)
        sent = re.search(r'sendMessage\(\s*(\w+)\s*,\s*over:\s*\w+', line)
        if sent and sent.group(1) in var_ops:
            session_ops.add(var_ops[sent.group(1)])

missing_ops = sorted(session_ops - provider_ops)
if missing_ops:
    fail(f"PacketTunnelProvider.swift handleAppMessage allowlist missing NEBackendClient session ops: {missing_ops}")
if len(session_ops) < 10:
    fail(f"Expected >= 10 NEBackendClient session operations, parsed only {sorted(session_ops)}")

APP_PLIST = (ROOT / "macos/SteerApp/Info.plist").read_text(encoding="utf-8")
TUNNEL_PLIST = (ROOT / "macos/SteerTunnel/Info.plist").read_text(encoding="utf-8")
for label, plist_text in (("SteerApp/Info.plist", APP_PLIST), ("SteerTunnel/Info.plist", TUNNEL_PLIST)):
    if not re.search(r"<key>CFBundleVersion</key>\s*<string>\$\(CURRENT_PROJECT_VERSION\)</string>", plist_text):
        fail(f"{label} CFBundleVersion must expand $(CURRENT_PROJECT_VERSION)")
if not re.search(r"<key>NEMachServiceName</key>\s*<string>\$\(STEER_APP_GROUP\)\.tunnel\.\$\(CURRENT_PROJECT_VERSION\)</string>", TUNNEL_PLIST):
    fail("SteerTunnel/Info.plist NEMachServiceName must be $(STEER_APP_GROUP).tunnel.$(CURRENT_PROJECT_VERSION)")
# Ensure default group + ".tunnel." + up to 10-digit build number stays well under Apple's 128-byte Mach name limit.
if len("group.org.example.steer") + len(".tunnel.") + 10 >= 128:
    fail("NEMachServiceName length budget exceeded")

if "SteerLocalDevHotSwap" in APP_PLIST:
    fail("SteerApp/Info.plist must never enable SteerLocalDevHotSwap in release builds")

LOCAL_DEV_SCRIPT = ROOT / "macos/scripts/install-local-dev.sh"
if not LOCAL_DEV_SCRIPT.is_file():
    fail("missing macos/scripts/install-local-dev.sh")
subprocess.run(["/bin/bash", "-n", str(LOCAL_DEV_SCRIPT)], check=True)

# Ensure Go packages linked into libsteerne.a do not install OS signal handlers that conflict with AppKit/SIGUSR1.
signal_re = re.compile(r"\bsignal\.(Notify|NotifyContext|Ignore|Reset)\b")
for rel_dir in ("go/cmd/steer-ne", "go/internal"):
    for go_file in (ROOT / rel_dir).rglob("*.go"):
        if go_file.name.endswith("_test.go"):
            continue
        if signal_re.search(go_file.read_text(encoding="utf-8")):
            fail(f"{go_file.relative_to(ROOT)} must not register OS signal handlers inside libsteerne.a")

print("macOS installer quarantine checks passed")
