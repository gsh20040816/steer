#!/usr/bin/env python3
"""Offline distribution tests. No signing key, UI, network or running VPN required."""
import base64
import datetime
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import urllib.error

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "macos/scripts"
sys.dont_write_bytecode = True


def module(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + ".py"))
    obj = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(obj)
    return obj


tap = module("homebrew-tap")
sign = module("distribution-profile")


class Distribution(unittest.TestCase):
    def test_tap(self):
        cask = {}
        calls = []

        def api(path="", payload=None):
            if not path:
                return dict(full_name=tap.TAP, private=False, permissions={"push": True},
                            archived=False, default_branch="main")
            if path == "/branches/main":
                return {}
            self.assertEqual(path, tap.FILE)
            if payload:
                calls.append(payload)
                cask.update(payload, sha="abc")
            if not cask:
                raise urllib.error.HTTPError("", 404, "", {}, None)
            return cask

        tap.api = api
        archive = Path(__file__)
        tap.update("v1.2.3")
        self.assertEqual(calls, [])
        tap.update("v1.2.3", archive)
        tap.update("v1.2.3", archive)
        self.assertEqual(len(calls), 1)
        text = base64.b64decode(cask["content"]).decode()
        self.assertIn(hashlib.sha256(archive.read_bytes()).hexdigest(), text)
        self.assertIn("v#{version}/steer-macos-arm64.zip", text)
        subprocess.run(["ruby", "-c"], input=text, text=True, check=True)
        for tag in ("v1.2.2", "v1.2.4-beta", "v1.2.4\nbad"):
            with self.assertRaises(ValueError):
                tap.update(tag, archive)
        with self.assertRaises(ValueError):
            tap.update("v1.2.3", SCRIPTS / "homebrew-tap.py")
        tap.update("v1.2.10", archive)
        self.assertEqual(calls[-1]["sha"], "abc")

    def test_profile(self):
        cert = b"test"
        for bundle, target in [(sign.APP, "SteerApp"), (sign.APP + ".packet-tunnel", "SteerTunnel")]:
            base = plistlib.loads((ROOT / "macos" / target / (target + ".entitlements")).read_bytes())
            rights = {**base, sign.NE: [sign.PROVIDER], "com.apple.application-identifier": sign.TEAM + "." + bundle,
                      "com.apple.developer.team-identifier": sign.TEAM}
            profile = dict(TeamIdentifier=[sign.TEAM], ProvisionsAllDevices=True, DeveloperCertificates=[cert],
                           ExpirationDate=datetime.datetime(2099, 1, 1), Entitlements=rights)
            args = (bundle, hashlib.sha1(cert).hexdigest(), base)
            self.assertEqual(sign.entitlements(profile, *args)[sign.NE], [sign.PROVIDER])
            for bad in [{"ProvisionedDevices": ["x"]}, {"TeamIdentifier": ["other"]},
                        {"DeveloperCertificates": []}, {"ExpirationDate": datetime.datetime(2000, 1, 1)},
                        {"Entitlements": {**rights, sign.NE: ["packet-tunnel-provider"]}}]:
                with self.assertRaises(ValueError):
                    sign.entitlements({**profile, **bad}, *args)

    def test_guards(self):
        script = SCRIPTS / "package-ne-zip.sh"
        missing = subprocess.run(["bash", str(script)], env={"PATH": "/usr/bin:/bin"}, capture_output=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn(b"Missing required", missing.stderr)
        text = script.read_text()
        steps = ["notarytool submit", '"$status" == Accepted', "stapler staple", "stapler validate",
                 'ditto -x -k "$work/final.zip"', 'stapler validate "$verified"', "spctl --assess",
                 'install -m 0644 "$work/final.zip"']
        self.assertEqual(sorted(map(text.index, steps)), list(map(text.index, steps)))
        info = plistlib.loads((ROOT / "macos/SteerTunnel/Info.plist").read_bytes())
        self.assertNotIn("NSExtension", info)
        self.assertEqual(info["NetworkExtension"]["NEProviderClasses"]["com.apple.networkextension.packet-tunnel"],
                         "PacketTunnelProvider")

    def test_updater(self):
        # Shell functions take precedence over the real system tools, including Homebrew.
        mocks = r'''
brew() {
    echo "brew $1" >&2
    case "$1" in
        list) [[ "$*" == "list --cask --versions steer" ]] || return 1; echo 'steer 0.15.8' ;;
        outdated) if [[ "$scenario" != current ]]; then echo steer; return 1; fi ;;
        fetch) if [[ "$scenario" == download ]]; then return 2; fi ;;
        --cache) echo "$archive_mock" ;;
        info) echo '{}' ;;
        upgrade) if [[ "$scenario" == install ]]; then return 2; fi ;;
    esac
}
plutil() {
    case "$2" in
        *url) echo 'https://github.com/Bovmelo/steer/releases/download/v1.0.0/steer-macos-arm64.zip' ;;
        *sha256) echo good ;;
        *) echo 1.0.0 ;;
    esac
}
shasum() { if [[ "$scenario" == hash ]]; then echo bad; else echo good; fi; }
osascript() { echo request-quit >&2; }
pgrep() { [[ "$scenario" == busy ]]; }
scutil() {
    if [[ "$scenario" == unknown ]]; then return 1; fi
    echo 'Available network connection services in the current set (*=enabled):'
    if [[ "$scenario" == vpn ]]; then state=Connected; else state=Disconnected; fi
    echo "* ($state) UUID VPN (com.bovmelo.steer) \"Steer\" [VPN:com.bovmelo.steer]"
}
codesign() { echo verified >&2; }
open() { echo reopened >&2; }
sleep() { :; }
'''
        script = (SCRIPTS / "update-steer.command").read_text()
        with tempfile.NamedTemporaryFile() as archive:
            for scenario in ("current", "hash", "download", "busy", "vpn", "unknown", "install", "ok"):
                run = subprocess.run(["bash", "-c", mocks + script], capture_output=True, text=True,
                                     env={"scenario": scenario, "archive_mock": archive.name, "PATH": "/usr/bin:/bin"})
                self.assertEqual(run.returncode == 0, scenario in ("current", "ok"), (scenario, run.stderr))
                self.assertEqual("request-quit" in run.stderr, scenario not in ("current", "hash", "download"))
                self.assertEqual("brew upgrade" in run.stderr, scenario in ("install", "ok"))
                self.assertEqual("reopened" in run.stderr, scenario == "ok")


if __name__ == "__main__":
    unittest.main()
