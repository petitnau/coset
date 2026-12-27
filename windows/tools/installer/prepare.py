#!/usr/bin/env python3
"""Extract the pinned public Homebrew bottle for macOS arm64 into local build storage."""
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess


SHA = "e7c507dc02c50a630db44948fc68ff4dea7c2bae64592d96d134952c2624ddc1"
BASE = "https://ghcr.io/v2/homebrew/core/makensis"
TOKEN = "https://ghcr.io/token?service=ghcr.io&scope=repository:homebrew/core/makensis:pull"
ROOT = Path(__file__).resolve().parents[3] / ".build/wininstaller"
KIT = ROOT / "makensis/3.13"


def install(folder):
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise ValueError("This bottle is only for Apple silicon macOS. Supply --nsis on other hosts.")
    archive = folder / "downloads/makensis.tar.gz"
    archive.parent.mkdir(parents=True, exist_ok=True)
    if not archive.is_file():
        curl = ["/usr/bin/curl", "--disable", "--fail", "--location", "--silent", "--show-error",
                "--proto", "=https", "--proto-redir", "=https", "--retry", "2", "--max-time", "180"]
        auth = json.loads(subprocess.check_output([*curl, TOKEN]))["token"]
        data = subprocess.check_output(
            [*curl, "--header", "@-", f"{BASE}/blobs/sha256:{SHA}"],
            input=f"Authorization: Bearer {auth}\n".encode(),
        )
        if hashlib.sha256(data).hexdigest() != SHA:
            raise ValueError("Unexpected Homebrew bottle digest")
        archive.write_bytes(data)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != SHA:
        raise ValueError("Invalid cached Homebrew bottle")
    subprocess.run(["/usr/bin/bsdtar", "-xf", archive, "-C", folder], check=True)


if __name__ == "__main__":
    install(ROOT)
    subprocess.run([KIT / "bin/makensis", "-VERSION"], check=True,
                   env={**os.environ, "NSISDIR": str(KIT / "share/nsis")})
    print(f" ready in {KIT}")
