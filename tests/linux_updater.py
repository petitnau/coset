#!/usr/bin/env python3
"""Exercise the actual Sparkle signing tool with disposable Linux and Windows fixtures."""
import argparse
import base64
import hashlib
import io
import json
from pathlib import Path
import plistlib
import runpy
import subprocess as sp
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = runpy.run_path(str(ROOT / "scripts/desktop-update.py"))


def windows_order():
    """Windows file properties must order candidates the same way as the feed."""
    numbers = runpy.run_path(str(ROOT / "windows/tools/installer/build.py"))["version_numbers"]
    versions = ["0.9.0", "1.0.0-dev10", "1.0.0-rc1", "1.0.0-rc3", "1.0.0-rc4", "1.0.0", "1.0.1-dev1"]
    values = [tuple(map(int, numbers(v).split("."))) for v in versions]
    assert all(len(v) == 4 and max(v) <= 65535 for v in values)
    assert all(a < b for a, b in zip(values, values[1:]))
    for version in ("1.0.0-rc0", "1.0.0-rc32768", "1.0.0-dev32768"):
        try:
            numbers(version)
        except ValueError:
            continue
        raise AssertionError(f"Invalid Windows build accepted: {version}")
    print("PASS  Windows installer versions increase from development to candidate to stable")


def package(home, version):
    # A tiny ar fixture with the same control record as CPack. Never install it.
    control = f"Package: coset-linux\nVersion: {version}\nArchitecture: amd64\n".encode()
    with tarfile.open(home / "control.tar.gz", "w:gz") as archive:
        entry = tarfile.TarInfo("./control")
        entry.size = len(control)
        archive.addfile(entry, io.BytesIO(control))
    path = home / ("example-" + version + ".deb")
    sp.run(["ar", "rcS", path, "control.tar.gz"], cwd=home, check=True)
    return path


def exercise(home, expose):
    tool = Path(sp.check_output([ROOT / "scripts/sparkle.sh"], text=True).strip()) / "bin/sign_update"
    secret = home / "fixture-key"
    output = sp.check_output(["swift", "-module-cache-path", ROOT / ".build/modules", "-", secret], text=True,
                             input="""import Foundation
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments.last!), options: .withoutOverwriting)
print(key.publicKey.rawRepresentation.base64EncodedString())
""").strip()
    plist = home / "fixture.plist"
    plist.write_bytes(plistlib.dumps({"SUPublicEDKey": output}))
    stage = home / "staging"
    stage.mkdir()
    stable = package(home, "1.0.0")
    candidate = package(home, "1.0.0~rc1")
    for inputs in [[], [("26.04", candidate)], [("25.10", stable)]]:
        try:
            TOOLS["prepare"](stage, "1.0.0", "Coset update", inputs)
        except ValueError:
            pass
        else:
            raise AssertionError("Unexpected update entry")
    payload = TOOLS["prepare"](stage, "1.0.0", "Cross-platform signing test.", [("26.04", stable)])
    data = TOOLS["sign"](payload, tool, ["--ed-key-file", secret], plist)
    envelope = json.loads(data)
    assert base64.b64decode(envelope["payload"]) == payload
    parsed = json.loads(payload[len(TOOLS["DOMAIN"]):])
    staged = stage / "coset-linux_1.0.0_ubuntu26.04_amd64.deb"
    assert staged.read_bytes() == stable.read_bytes()
    assert parsed["packages"] == [dict(ubuntu="26.04", architecture="amd64", bytes=stable.stat().st_size,
                                       sha256=hashlib.sha256(stable.read_bytes()).hexdigest())]
    archive = home / "windows.zip"
    with zipfile.ZipFile(archive, "w") as fixture:
        fixture.writestr("test.txt", b"Generated for the offline feed test.")
    setup = home / "setup.bin"
    setup.write_bytes(b"MZ inert test for Windows Setup selection")
    for candidate in ["1.0.0-rc1", "1.0.0-dev2", "1.0"]:
        try:
            TOOLS["windows_payload"](candidate, "Test", archive, setup)
        except ValueError:
            pass
        else:
            raise AssertionError("Unexpected Windows development update")
    windows = TOOLS["windows_payload"]("1.0.0", "Cross-platform signing test.", archive, setup)
    signed = TOOLS["sign"](windows, tool, ["--ed-key-file", secret], plist)
    assert base64.b64decode(json.loads(signed)["payload"]) == windows
    parsed = json.loads(windows[len(TOOLS["WINDOWS"]):])
    assert parsed["packages"] == [
        dict(system="windows", architecture="x64", format=kind, bytes=p.stat().st_size,
             sha256=TOOLS["digest"](p)) for kind, p in (("zip", archive), ("setup", setup))]
    if expose:
        # Only the test public key, envelopes and non-installable fixtures leave
        # the temporary directory so the Qt check can consume them on either desktop.
        expose.mkdir(exist_ok=True, parents=True)
        (expose / "fixture.pub").write_text(output)
        (expose / "fixture.json").write_bytes(data)
        (expose / "fixture.ar").write_bytes(stable.read_bytes())
        (expose / "fixture.windows.json").write_bytes(signed)
        (expose / "fixture.zip").write_bytes(archive.read_bytes())
        (expose / "fixture.setup").write_bytes(setup.read_bytes())
    print("PASS  Linux and Windows manifests signed with one disposable identity")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--fixture", type=Path)
    args = cli.parse_args()
    windows_order()
    with tempfile.TemporaryDirectory(prefix="coset-signer-") as folder:
        exercise(Path(folder), args.fixture)
