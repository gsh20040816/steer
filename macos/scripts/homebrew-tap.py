#!/usr/bin/env python3
"""Publish the stable cask with an optimistic SHA check, using only the tap token."""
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
FILE = "/contents/Casks/steer.rb"
VERSION = r"[0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8}"


def render(version, sha):
    if not re.fullmatch(VERSION, version) or not re.fullmatch("[0-9a-f]{64}", sha):
        raise ValueError("invalid stable version or SHA-256")
    return f'''cask "steer" do
  version "{version}"
  sha256 "{sha}"

  url "https://github.com/{RELEASE}/releases/download/v#{{version}}/steer-macos-arm64.zip"
  name "Steer"
  desc "Rule-based VPN client for macOS"
  homepage "https://github.com/{RELEASE}"

  depends_on arch: :arm64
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


def update(tag, archive=None):
    if not re.fullmatch("v" + VERSION, tag):
        raise ValueError("tap only accepts stable vX.Y.Z tags")
    version = tag[1:]
    repo = api()
    # permissions.push describes a user, not an installation. The mint step
    # explicitly requests contents:write; verify its repository scope separately.
    if repo["full_name"].lower() != TAP.lower() or repo["private"] or repo["archived"] or repo.get("disabled"):
        raise RuntimeError("public active tap repository required")
    api("/branches/" + urllib.parse.quote(repo["default_branch"], safe=""))
    try:
        current = api(FILE)
    except urllib.error.HTTPError as failure:
        failure.close()
        if failure.code != 404:
            raise
        current = None
    prior = ""
    if current:
        prior = base64.b64decode(current["content"]).decode()
        previous = re.search(r'^  version "(' + VERSION + r')"$', prior, re.M)
        if not previous or tuple(map(int, previous[1].split("."))) > tuple(map(int, version.split("."))):
            raise ValueError("unrecognized cask or downgrade refused")
    if archive is None:
        return
    with Path(archive).open("rb") as stream:
        data = render(version, hashlib.file_digest(stream, "sha256").hexdigest())
    if prior == data:
        return
    if current and previous[1] == version:
        raise ValueError("refusing to replace a published version with a different archive")
    payload = {"message": f"steer {version}", "content": base64.b64encode(data.encode()).decode()}
    if current:
        payload["sha"] = current["sha"]
    api(FILE, payload)
    if base64.b64decode(api(FILE)["content"]).decode() != data:
        raise RuntimeError("tap readback mismatch")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("tag")
    parser.add_argument("--archive", type=Path)
    args = parser.parse_args()
    update(args.tag, args.archive)
