"""Install the Mac icon after the build has finalized its Info.plist."""
from pathlib import Path
import plistlib
from shutil import copyfile
import sys

BRAND = Path(__file__).resolve().parents[1] / "brand"


def icon(info):
    # A release candidate shares the stable bundle ID. Nightly drops the
    # candidate marker when it sets its own bundle ID and build number.
    stable = (info["CFBundleIdentifier"] == "studio.coset.editor"
              and "CosetCandidate" not in info and "-" not in info["CFBundleShortVersionString"])
    return BRAND / ("Coset.icns" if stable else "CosetPreview.icns")


if __name__ == "__main__":
    contents = Path(sys.argv[1])
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    copyfile(icon(info), contents / "Resources" / "Coset.icns")
