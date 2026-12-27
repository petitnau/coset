#!/bin/bash
# Exercise the release layout without a distribution certificate, prompts
# or an upload. Only the disposable test bundle is re-signed, ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/distribution.sh
unset COSET_RELEASE_SIGN_IDENTITY
stage=$(mktemp -d "$PWD/.build/signing-test-XXXXXX")
trap 'rm -rf "$stage"' EXIT
build="$stage/Release"
mkdir "$build"
app="$build/Coset.app"
fail() { echo "FAIL  $*" >&2; exit 1; }

pin=0123456789ABCDEF0123456789ABCDEF01234567
if echo "  1) $pin \"Apple Development: Test\"" | coset_has_distribution_identity "$pin"; then
    fail "Development identity matched public channel"
fi
if echo "  1) $pin \"Developer ID Installer: Test\"" | coset_has_distribution_identity "$pin"; then
    fail "Installer identity matched application"
fi
echo "  1) $pin \"Developer ID Application: Test\"" | coset_has_distribution_identity "$pin"
[[ $(coset_release_identity "$build") == - ]] || fail "No preview on clean checkout"
if COSET_RELEASE_SIGN_IDENTITY= coset_release_identity "$build" 2>/dev/null; then fail "Empty override"; fi
echo invalid > "$build/signing-identity.local"
if coset_release_identity "$build" 2>/dev/null; then fail "Invalid local configuration"; fi
mv "$build/signing-identity.local" "$stage/invalid"
mkdir "$app"
if coset_release_identity "$build" 2>/dev/null; then fail "Silent downgrade"; fi
echo "PASS  Separate signing channels, malformed configuration and silent downgrade checks"

ditto .build/Checks/Coset.app "$app"
[[ $(coset_release_identity "$build") == - ]] || fail "Ad hoc fixture"
# Exercise the real traversal. Never select a real signing identity here.
signed=0
fixture_sign() {
    local item=$1
    shift
    /usr/bin/codesign --force --sign - --timestamp=none --options runtime "$@" "$item" 2>"$stage/signing.log" ||
        { cat "$stage/signing.log" >&2; return 1; }
    signed=$((signed + 1))
}
coset_distribution_components "$app" fixture_sign
expected=7
if [[ -f "$app/Contents/Helpers/coset-tex" ]]; then expected=8; fi
[[ "$signed" == "$expected" ]] || fail "Incorrect number of signatures"
codesign --verify --deep --strict --all-architectures "$app"
check_fixture() {
    local details
    details=$(/usr/bin/codesign --display --verbose=4 "$1" 2>&1) || return 1
    grep -Eq '^CodeDirectory .*flags=0x[[:xdigit:]]+\([^)]*runtime[,)]' <<<"$details"
}
coset_distribution_components "$app" check_fixture
distribution_identity="$pin"
if coset_verify_component "$app" 2>/dev/null; then fail "Ad hoc app passed Developer ID verification"; fi
scripts/check-worker.sh .build/Checks/Coset.app/Contents/Helpers/coset "$app/Contents/Helpers/coset" "$stage/comparison"
if scripts/check-worker.sh "$app/Contents/Helpers/coset" "$app/Contents/MacOS/Coset" "$stage/different" >/dev/null 2>&1; then
    fail "Changed worker accepted as a matching one"
fi
if [[ -f "$app/Contents/Helpers/coset-tex" ]]; then
    scripts/check-worker.sh typeset/.build/native/coset-tex "$app/Contents/Helpers/coset-tex" "$stage/worker"
fi
echo "PASS  $signed hardened signatures on the test app, Sparkle and helpers, verified worker bytes"
