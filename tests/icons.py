"""Check release artwork without running a compiler or signing a build."""
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
brand = root / "brand"
stable = (brand / "Coset.icns").read_bytes()
preview = (brand / "CosetPreview.icns").read_bytes()
assert stable != preview

# Reuse the same destination. An RC and its stable successor can have
# identical display versions and bundle identifiers.
with tempfile.TemporaryDirectory() as temp:
    app = Path(temp)
    (app / "Resources").mkdir()
    base = plistlib.loads((root / "mac/Info.plist").read_bytes())
    base.pop("CosetCandidate", None)
    for fields, expected in [
        ({"CosetCandidate": "RC4"}, preview),
        ({}, stable),
        ({"CFBundleIdentifier": "studio.coset.nightly"}, preview),
        ({"CFBundleShortVersionString": "1.0.0-dev5"}, preview),
    ]:
        (app / "Info.plist").write_bytes(plistlib.dumps({**base, **fields}))
        subprocess.run([sys.executable, "-B", root / "scripts/app_icon.py", app], check=True)
        assert (app / "Resources" / base["CFBundleIconFile"]).read_bytes() == expected

    if shutil.which("cmake"):
        check = app / "channel.cmake"
        check.write_text('include(brand/Icons.cmake)\nfile(WRITE "${RESULT}" "${COSET_ICON_PNG}\\n${COSET_ICON_ICO}")\n')
        for build in ("rc4", "", "dev5"):
            result = app / "icons.txt"
            subprocess.run(["cmake", f"-DCOSET_BUILD={build}", f"-DRESULT={result}", "-P", check],
                           cwd=root, check=True)
            suffix = "Preview" if build else ""
            assert result.read_text().splitlines() == [
                (brand / f"Icon{suffix}-128.png").as_posix(), (brand / f"Coset{suffix}.ico").as_posix()]

for suffix, site, mac in [("", "icon", stable), ("Preview", "preview", preview)]:
    ico = (brand / f"Coset{suffix}.ico").read_bytes()
    png = (brand / f"Icon{suffix}-128.png").read_bytes()
    assert png == (root / f"site/{site}.png").read_bytes()
    assert struct.unpack_from("<HHH", ico) == (0, 1, 5)
    for i, size in enumerate((16, 32, 64, 128, 256)):
        w, h, count, offset = struct.unpack_from("<BB6xII", ico, 6 + 16 * i)
        image = ico[offset:offset + count]
        assert (w or 256) == (h or 256) == size
        assert len(image) == count and image.startswith(b"\x89PNG\r\n\x1a\n") and image in mac
        if size == 128:
            assert image == png
print("PASS  Stable and prerelease icons match the selected desktop and website assets")
