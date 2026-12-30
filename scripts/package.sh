#!/bin/bash
# Prepare the GitHub release assets. Publishing is a separate step.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -B scripts/typeset.py --clean
app=.build/Release/Coset.app
info="$app/Contents/Info.plist"
repo=https://github.com/petitnau/coset
# Both the source and the actual app must be stable before accessing
# the signing account. A leftover RC app must never enter a public feed.
python3 - "$info" <<'PYINFO'
from pathlib import Path
import plistlib
import sys
source, built = (plistlib.loads(Path(p).read_bytes()) for p in ("mac/Info.plist", sys.argv[1]))
if "CosetCandidate" in source or "CosetCandidate" in built:
    raise SystemExit("Private candidate. The public Mac updater only accepts stable builds.")
for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "SUPublicEDKey"):
    if built[key] != source[key]:
        raise SystemExit(f"Rebuild the release app before packaging. The app differs at {key}.")
PYINFO
cmp brand/Coset.icns "$app/Contents/Resources/Coset.icns"
source scripts/distribution.sh
distribution_identity=$(coset_release_identity .build/Release)
if [[ "$distribution_identity" != - ]]; then
    coset_verify_distribution "$app" stapled
elif ! coset_is_adhoc "$app"; then
    echo "Configure and verify the Developer ID release before packaging." >&2
    exit 1
fi
sparkle=$(scripts/sparkle.sh)
account=studio.coset.editor
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")" == "$account" ]]
codesign --verify --deep --strict "$app"
for exe in "$app"/Contents/{MacOS/Coset,Helpers/coset}; do
    lipo "$exe" -verify_arch arm64 x86_64
done
stage=$(mktemp -d "$PWD/.build/packages-XXXXXX")
prefix="$repo/releases/download/v$version/"
ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/Coset-macOS.zip"
cp docs/Release.md "$stage/Coset-macOS.md"
"$sparkle/bin/generate_appcast" --account "$account" --maximum-deltas 0 \
    --embed-release-notes --download-url-prefix "$prefix" --link "$repo" "$stage"
signature=$(python3 - "$info" "$stage" "$prefix" <<'PY'
import plistlib
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

info = plistlib.loads(Path(sys.argv[1]).read_bytes())
root = Path(sys.argv[2])
zipfile = root / "Coset-macOS.zip"
feed = ET.parse(root / "appcast.xml")
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
item, = feed.findall("./channel/item")
assert item.findtext(ns+"version") == info["CFBundleVersion"]
assert item.findtext(ns+"shortVersionString") == info["CFBundleShortVersionString"]
assert feed.findtext(".//"+ns+"bundleIdentifier") == info["CFBundleIdentifier"]
assert info["SUFeedURL"] == "https://github.com/petitnau/coset/releases/latest/download/appcast.xml"
enclosure = item.find("enclosure")
assert enclosure.get("url") == sys.argv[3] + zipfile.name
assert int(enclosure.get("length")) == zipfile.stat().st_size
print(enclosure.attrib[ns+"edSignature"])
PY
)
swiftc -module-cache-path .build/modules scripts/verify-update.swift -o "$stage/verify-update"
"$stage/verify-update" "$info" "$stage" "$signature"
ditto -x -k "$stage/Coset-macOS.zip" "$stage/check"
codesign --verify --deep --strict --all-architectures "$stage/check/Coset.app"
if [[ "$distribution_identity" != - ]]; then coset_verify_distribution "$stage/check/Coset.app" stapled; fi
cmp "$info" "$stage/check/Coset.app/Contents/Info.plist"
archives=(Coset-macOS.zip appcast.xml)
if [[ -f "$app/Contents/Helpers/coset-tex" ]]; then
    # Keep the source ZIP out of Sparkle's scan of installable archives.
    lipo "$app/Contents/Helpers/coset-tex" -verify_arch arm64 x86_64
    scripts/check-worker.sh typeset/.build/native/coset-tex "$app/Contents/Helpers/coset-tex" "$stage/compare"
    python3 -B typeset/Native/source.py
    cp typeset/.build/CosetTypeset-source.zip "$stage/"
    archives+=(CosetTypeset-source.zip)
fi
(cd "$stage" && shasum -a 256 "${archives[@]}" > SHA256SUMS)
mkdir -p dist
for file in "${archives[@]}" SHA256SUMS; do cp "$stage/$file" dist/; done
echo "Verified Coset $version in dist/"
