#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == --release ]]; then
    python3 -B scripts/typeset.py --clean
else
    python3 -B scripts/typeset.py
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
export CFLAGS="${CFLAGS:--mmacosx-version-min=14.0}"
build=.build/Local
id=studio.coset.local
identity=-
distribution_identity=-
swiftflags=(-O -whole-module-optimization)
more=()
case "${1:-}" in
    --release)
        build=.build/Release
        id=studio.coset.editor
        source scripts/distribution.sh
        distribution_identity=$(coset_release_identity "$build")
        ;;
    --nightly)
        build=.build/Nightly
        id=studio.coset.nightly
        swiftflags+=(-D COSET_NIGHTLY)
        # A local signing choice must never carry over to a public release.
        # Once configured, abort if the cert is unavailable. Falling back to
        # an ad hoc build would change the identity trusted by Keychain.
        if [[ -n "${COSET_NIGHTLY_SIGN_IDENTITY:-}" || -e "$build/signing-identity.local" ]]; then
            identity=${COSET_NIGHTLY_SIGN_IDENTITY:-$(cat "$build/signing-identity.local")}
            if [[ ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
                echo "Expected the 40-digit fingerprint of an Apple Development signing identity." >&2
                exit 1
            fi
            if ! /usr/bin/security find-identity -v -p codesigning |
                awk -v id="$identity" 'toupper($2) == toupper(id) && $3 == "\"Apple" && $4 == "Development:" { found=1 } END { exit !found }'; then
                echo "The configured Apple Development identity is unavailable. Nightly was not replaced." >&2
                exit 1
            fi
        fi
        ;;
    --tests|--qa)
        build=.build/QA
        id=studio.coset.qa
        if [[ "$1" == "--tests" ]]; then
            build=.build/Checks
            id=studio.coset.checks
        fi
        swiftflags=(-Onone -D COSET_QA -j 5)
        more+=(tests/QA.swift tests/DesktopPairQA.swift tests/DesktopUIQA.swift tests/WorkspaceQA.swift tests/ProjectLifecycleQA.swift tests/GitQA.swift tests/ReadingQA.swift tests/RecoveryQA.swift tests/ReferenceQA.swift tests/CitationQA.swift tests/CompletionQA.swift tests/WritingQA.swift)
        ;;
    "") ;;
    *) echo "Use scripts/build.sh [--release|--nightly|--tests|--qa]" >&2; exit 2 ;;
esac
sparkleflags=()
sign_options=()
if [[ "$id" == studio.coset.nightly ]]; then
    sign_options=(--options runtime)
else
    sparkle=$(scripts/sparkle.sh)
    sparkleflags=(-F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker '@executable_path/../Frameworks')
fi
mkdir -p .build/modules "$build"
stage=$(mktemp -d "$PWD/.build/bundle-XXXXXX")
app="$stage/Coset.app/Contents"
mkdir -p "$app/"{Resources,MacOS,Helpers,Frameworks}
if [[ ! -f .build/Coset.icns || scripts/icon.swift -nt .build/Coset.icns || brand/Monogram.svg -nt .build/Coset.icns ]]; then
    swiftc -module-cache-path .build/modules scripts/icon.swift -o .build/MakeIcon
    .build/MakeIcon .build/Coset.iconset
fi
cp mac/Info.plist "$app/Info.plist"
if [[ "$id" != studio.coset.editor ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" "$app/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$app/Info.plist"
    if /usr/libexec/PlistBuddy -c "Print :CosetCandidate" "$app/Info.plist" >/dev/null 2>&1; then
        /usr/libexec/PlistBuddy -c "Delete :CosetCandidate" "$app/Info.plist"
    fi
    # Keep the Alternate Finder handler for the installable Nightly.
    # Local and disposable QA builds have no document registration.
    if [[ "$id" != studio.coset.nightly ]]; then
        /usr/libexec/PlistBuddy -c "Delete :CFBundleDocumentTypes" "$app/Info.plist"
    fi
fi
if [[ "$id" == studio.coset.nightly ]]; then
    for property in CFBundleName CFBundleDisplayName; do
        /usr/libexec/PlistBuddy -c "Set :$property Coset Nightly" "$app/Info.plist"
    done
    # Label trial builds independently of the public appcast.
    if [[ -n "${COSET_NIGHTLY_VERSION:-}" ]]; then
        [[ "$COSET_NIGHTLY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
        [[ "${COSET_NIGHTLY_BUILD:-}" =~ ^[0-9]+$ ]]
        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $COSET_NIGHTLY_VERSION" "$app/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $COSET_NIGHTLY_BUILD" "$app/Info.plist"
    fi
fi
if [[ "$id" != studio.coset.nightly ]]; then
    ditto "$sparkle/Sparkle.framework" "$app/Frameworks/Sparkle.framework"
    cp "$sparkle/LICENSE" "$app/Resources/Sparkle-LICENSE.txt"
fi
typeset=typeset/Sources/CosetTypeset
cp .build/Coset.icns docs/ThirdParty.txt "$typeset/Typeset.sb" "$app/Resources/"
# Opt in explicitly. A checkout without the separate native worker still
# builds the normal MacTeX-backed app and never downloads TeX during a build.
if [[ "${COSET_PAGE_ENGINE:-0}" == 1 ]]; then
    engine=typeset/.build/native
    lipo "$engine/coset-tex" -verify_arch arm64 x86_64
    cp "$engine/coset-tex" "$app/Helpers/"
    cp "$typeset/Pages.sb" "$app/Resources/"
    ditto "$engine/Notices" "$app/Resources/TeX-Notices"
fi
ditto demo "$app/Resources/Example"
archs=("$(uname -m)")
if [[ "$id" == studio.coset.editor || "$id" == studio.coset.nightly ]]; then
    archs=(arm64 x86_64)
    # Keep local paths out of distributed panic locations.
    localpaths="--remap-path-prefix=$HOME=~"
    # Cargo splits target flags on whitespace. Only add the more specific
    # remapping when it can be passed intact. The last matching prefix wins.
    if [[ "$PWD" != *[[:space:]]* ]]; then localpaths+=" --remap-path-prefix=$PWD=."; fi
    export CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS="${CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS:-} $localpaths"
    export CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS="${CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS:-} $localpaths"
fi
for arch in "${archs[@]}"; do
    rustarch=$arch
    if [[ "$arch" == arm64 ]]; then rustarch=aarch64; fi
    if [[ "$id" == studio.coset.editor || "$id" == studio.coset.nightly ]]; then
        cargo build --locked --release --target "$rustarch-apple-darwin"
        rust="$PWD/target/$rustarch-apple-darwin/release"
    elif [[ "$id" == studio.coset.checks ]]; then
        cargo build --locked --release --features loopback-tests --target-dir .build/check-service
        rust="$PWD/.build/check-service/release"
    else
        cargo build --locked --release
        rust="$PWD/target/release"
    fi
    dir="$stage/$arch"
    mkdir -p "$dir"
    common=(-parse-as-library -swift-version 5 -target "$arch-apple-macos14.0" -module-cache-path .build/modules -file-prefix-map "$HOME=~")
    # Compile the same standalone module for both architectures without
    # embedding a second runtime or shipping a separate resource bundle.
    module="$build/Typeset/$arch"
    mkdir -p "$module"
    testflags=()
    if [[ "$id" == studio.coset.checks ]]; then testflags+=(-enable-testing -D COSET_QA); fi
    swiftc "${common[@]}" -O -whole-module-optimization ${testflags[@]+"${testflags[@]}"} \
        -module-name CosetTypeset -emit-module -emit-module-path "$module/CosetTypeset.swiftmodule" \
        -emit-library -static "$typeset"/*.swift -o "$module/libCosetTypeset.a"
    swiftc "${common[@]}" "${swiftflags[@]}" -import-objc-header mac/Bridge.h "$rust/libcoset_desktop.a" \
        -I "$module" -L "$module" -lCosetTypeset \
        ${sparkleflags[@]+"${sparkleflags[@]}"} \
        desktop/ui/*.swift mac/Coset/*.swift ${more[@]+"${more[@]}"} -o "$dir/Coset"
    cp "$rust/coset" "$dir/Service"
done
for name in Coset Service; do
    case "$name" in
        Coset) output="$app/MacOS/Coset" ;;
        Service) output="$app/Helpers/coset" ;;
    esac
    if [[ ${#archs[@]} == 1 ]]; then
        cp "$stage/${archs[0]}/$name" "$output"
    else
        lipo -create "$stage/arm64/$name" "$stage/x86_64/$name" -output "$output"
        lipo "$output" -verify_arch arm64 x86_64
    fi
done
if [[ "$id" == studio.coset.editor || "$id" == studio.coset.nightly ]]; then
    # Strip the linker's debug map, which can retain absolute archive paths.
    strip -S "$app/MacOS/Coset"
    if LC_ALL=C grep -aFq "$HOME/" "$app/MacOS/Coset" "$app/Helpers/"*; then
        echo "Private build paths found in the release" >&2
        exit 1
    fi
fi
nightly_runtime() {
    local arch details
    for arch in arm64 x86_64; do
        details=$(/usr/bin/codesign --display --verbose=4 --arch "$arch" "$1" 2>&1) || return 1
        grep -Eq '^CodeDirectory .*flags=0x[[:xdigit:]]+\([^)]*runtime[,)]' <<<"$details" || return 1
    done
}

# Avoid asking for the development key again for identical private helpers.
# Verify the pinned certificate and compare both executables under the same
# signature on temporary copies. The main app is always signed anew.
sign_helper() {
    local name=$1
    local previous="$build/Coset.app/Contents/Helpers/$name" next="$app/Helpers/$name"
    local tmp="$stage/compare-$name"
    if [[ "$id" == studio.coset.nightly && "$identity" != - && -f "$previous" && ! -L "$previous" ]]; then
        mkdir "$tmp"
        cp "$previous" "$tmp/signed"
        if codesign --verify --strict --all-architectures -R="certificate leaf = H\"$identity\"" "$tmp/signed" 2>/dev/null &&
            nightly_runtime "$tmp/signed" &&
            scripts/check-worker.sh "$tmp/signed" "$next" "$tmp/compare" >/dev/null 2>&1; then
            cp "$tmp/signed" "$next"
            echo "Reused verified signature for unchanged $name" >&2
            return
        fi
    fi
    codesign --force --sign "$identity" ${sign_options[@]+"${sign_options[@]}"} "$next"
}
if [[ "$id" == studio.coset.editor && "$distribution_identity" != - ]]; then
    coset_distribution_components "$stage/Coset.app" coset_sign_component
    coset_verify_distribution "$stage/Coset.app"
    if [[ -d "$build/Coset.app" ]] && ! coset_is_adhoc "$build/Coset.app"; then
        scripts/check-app-identity.sh "$id" "$build/Coset.app" "$stage/Coset.app"
    fi
else
    if [[ -f "$app/Helpers/coset-tex" ]]; then sign_helper coset-tex; fi
    sign_helper coset
    codesign --force --sign "$identity" ${sign_options[@]+"${sign_options[@]}"} "$stage/Coset.app"
fi
codesign --verify --deep --strict --all-architectures "$stage/Coset.app"
if [[ "$id" == studio.coset.nightly ]]; then
    for program in "$stage/Coset.app" "$app"/Helpers/*; do
        nightly_runtime "$program" || { echo "Nightly requires the hardened runtime on both architectures." >&2; exit 1; }
    done
fi
if [[ "$id" == studio.coset.nightly && -d "$build/Coset.app" ]]; then
    old_signature=$(codesign --display --verbose=2 "$build/Coset.app" 2>&1)
    if [[ "$old_signature" != *"Signature=adhoc"* ]]; then
        scripts/check-nightly-identity.sh "$build/Coset.app" "$stage/Coset.app"
    fi
fi
if [[ -e "$build/Coset.app" ]]; then mv "$build/Coset.app" "$stage/Previous.app"; fi
mv "$stage/Coset.app" "$build/Coset.app"
echo "$PWD/$build/Coset.app"
