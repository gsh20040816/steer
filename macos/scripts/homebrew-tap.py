#!/usr/bin/env python3
"""Publish the stable or alpha cask with an optimistic SHA check, using only the tap token."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import urllib.error
import urllib.parse
import urllib.request

TAP = os.environ["HOMEBREW_TAP_REPOSITORY"]
RELEASE = os.environ["RELEASE_REPOSITORY"]
if not re.fullmatch(r"[A-Za-z0-9-]+/homebrew-[A-Za-z0-9_.-]+", TAP) or not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+", RELEASE):
    raise ValueError("invalid GitHub repository")
STABLE = "steer"
ALPHA = "steer@alpha"
VERSION = r"[0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8}(?:-alpha\.[0-9]{1,8})?"


def path(cask):
    return f"/contents/Casks/{cask}.rb"


def order(version):
    """Sort key: alpha.N precedes the final release with the same base version."""
    base, _, alpha = version.partition("-alpha.")
    return tuple(map(int, base.split("."))), not alpha, int(alpha or 0)


def render(cask, version, sha):
    if not re.fullmatch(VERSION, version) or not re.fullmatch("[0-9a-f]{64}", sha):
        raise ValueError("invalid version or SHA-256")
    if cask == STABLE and "-" in version:
        raise ValueError("stable cask refuses prereleases")
    owner, name = TAP.lower().split("/homebrew-")
    conflict = f'  conflicts_with cask: "{owner}/{name}/{STABLE}"\n' if cask == ALPHA else ""
    return f'''cask "{cask}" do
  version "{version}"
  sha256 "{sha}"

  url "https://github.com/{RELEASE}/releases/download/v#{{version}}/steer-macos-arm64.zip"
  name "Steer"
  desc "Rule-based VPN client for macOS"
  homepage "https://github.com/{RELEASE}"

{conflict}  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Steer.app"
end
'''


def api(path="", payload=None):
    request = urllib.request.Request(
        "https://api.github.com/repos/" + TAP + path,
        headers={"Authorization": "Bearer " + os.environ["TAP_INSTALLATION_TOKEN"],
                 "Accept": "application/vnd.github+json", "Content-Type": "application/json"},
        data=json.dumps(payload).encode() if payload else None, method="PUT" if payload else "GET")
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def read(cask):
    """Return the current file and its version, or (None, None) before the first release."""
    try:
        current = api(path(cask))
    except urllib.error.HTTPError as failure:
        failure.close()
        if failure.code != 404:
            raise
        return None, None
    text = base64.b64decode(current["content"]).decode()
    found = re.search(r'^  version "(' + VERSION + r')"$', text, re.M)
    if not found or (cask == STABLE and "-" in found[1]):
        raise ValueError("unrecognized cask")
    return {"sha": current["sha"], "text": text}, found[1]


def write(cask, current, previous, version, checksum):
    data = render(cask, version, checksum)
    if current and current["text"] == data:
        return
    if previous == version:
        raise ValueError("refusing to replace a published version with a different archive")
    payload = {"message": f"{cask} {version}", "content": base64.b64encode(data.encode()).decode()}
    if current:
        payload["sha"] = current["sha"]
    api(path(cask), payload)
    if base64.b64decode(api(path(cask))["content"]).decode() != data:
        raise RuntimeError("tap readback mismatch")


def update(tag, archive=None):
    if not re.fullmatch("v" + VERSION, tag):
        raise ValueError("tap only accepts vX.Y.Z and vX.Y.Z-alpha.N tags")
    version = tag[1:]
    cask = ALPHA if "-" in version else STABLE
    repo = api()
    # permissions.push describes a user, not an installation. The mint step
    # explicitly requests contents:write; verify its repository scope separately.
    if repo["full_name"].lower() != TAP.lower() or repo["private"] or repo["archived"] or repo.get("disabled"):
        raise RuntimeError("public active tap repository required")
    api("/branches/" + urllib.parse.quote(repo["default_branch"], safe=""))
    current, previous = read(cask)
    if previous and order(previous) > order(version):
        raise ValueError("downgrade refused")
    # A final release also moves alpha users forward, unless they already run something newer.
    promoted, alpha = read(ALPHA) if cask == STABLE else (None, None)
    if archive is None:
        return
    with Path(archive).open("rb") as stream:
        checksum = hashlib.file_digest(stream, "sha256").hexdigest()
    write(cask, current, previous, version, checksum)
    if promoted and order(alpha) <= order(version):
        write(ALPHA, promoted, alpha, version, checksum)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("tag")
    parser.add_argument("--archive", type=Path)
    args = parser.parse_args()
    update(args.tag, args.archive)
