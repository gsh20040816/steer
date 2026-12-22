#!/usr/bin/env python3
"""Validate Developer ID profiles before signing; never dump profile or key data."""
import datetime
import hashlib
import os
import plistlib
import subprocess
import sys
from pathlib import Path

TEAM = os.environ["APPLE_TEAM_ID"]
APP = os.environ["APP_BUNDLE_ID"]
TUNNEL = os.environ["TUNNEL_BUNDLE_ID"]
NE = "com.apple.developer.networking.networkextension"
PROVIDER = "packet-tunnel-provider-systemextension"
GROUP = os.environ["APP_GROUP_ID"]


def entitlements(profile, identifier, fingerprint, base):
    if identifier not in (APP, TUNNEL):
        raise ValueError("unexpected bundle ID")
    if profile.get("TeamIdentifier") != [TEAM] or not profile.get("ProvisionsAllDevices") or profile.get("ProvisionedDevices"):
        raise ValueError("expected all-device Developer ID profile for Steer team")
    if profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc) <= datetime.datetime.now(datetime.timezone.utc):
        raise ValueError("expired profile")
    if fingerprint.upper() not in {hashlib.sha1(der).hexdigest().upper() for der in profile["DeveloperCertificates"]}:
        raise ValueError("profile does not include the signing certificate")
    rights = profile["Entitlements"]
    qualified = TEAM + "." + identifier
    if rights.get("com.apple.application-identifier") != qualified or rights.get("com.apple.developer.team-identifier") != TEAM:
        raise ValueError("profile team or application identifier mismatch")
    if PROVIDER not in rights.get(NE, []) or rights.get("get-task-allow") or rights.get("com.apple.security.get-task-allow"):
        raise ValueError("missing Developer ID packet tunnel permission or debug profile")
    if identifier == APP and rights.get("com.apple.developer.system-extension.install") is not True:
        raise ValueError("host profile cannot install system extensions")
    if GROUP not in rights.get("com.apple.security.application-groups", []):
        raise ValueError("missing Steer app group")
    return {**base, "com.apple.security.application-groups": [GROUP], NE: [PROVIDER], "com.apple.developer.team-identifier": TEAM,
            "com.apple.application-identifier": qualified}


if __name__ == "__main__":
    bundle, base, fingerprint, output = sys.argv[1:]
    contents = Path(bundle) / "Contents"
    identifier = plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleIdentifier"]
    profile = plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", contents / "embedded.provisionprofile"]))
    signed = entitlements(profile, identifier, fingerprint, plistlib.loads(Path(base).read_bytes()))
    Path(output).write_bytes(plistlib.dumps(signed))
