#!/bin/bash
# Sourced only by the public build, packaging and notarization tools.
# Never ask for a signing key while building the local or test app.

coset_is_adhoc() {
    local display
    display=$(/usr/bin/codesign --display --verbose=2 "$1" 2>&1) || return 1
    [[ "$display" == *"Signature=adhoc"* ]]
}

coset_has_distribution_identity() {
    /usr/bin/awk -v id="$1" 'toupper($2) == toupper(id) && $3 == "\"Developer" && $4 == "ID" && $5 == "Application:" { found=1 } END { exit !found }'
}

# Leave the old preview workflow available for unconfigured checkouts.
# After the first Developer ID build, a lost setting must never cause a
# silent fallback. The SHA-1 fingerprint names a Keychain certificate.
coset_release_identity() {
    local build=$1 file="$1/signing-identity.local" pin
    if [[ -n "${COSET_RELEASE_SIGN_IDENTITY+x}" ]]; then
        pin=$COSET_RELEASE_SIGN_IDENTITY
    elif [[ -e "$file" || -L "$file" ]]; then
        [[ -f "$file" && ! -L "$file" ]] || { echo "Invalid public signing configuration." >&2; return 1; }
        pin=$(cat "$file") || return 1
    elif [[ -e "$build/Coset.app" ]] && ! coset_is_adhoc "$build/Coset.app"; then
        echo "Configure the Developer ID Application certificate before replacing a signed release." >&2
        return 1
    else
        echo -
        return
    fi
    if [[ ! "$pin" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        echo "Expected the 40-digit fingerprint of a Developer ID Application certificate." >&2
        return 1
    fi
    if ! /usr/bin/security find-identity -v -p codesigning | coset_has_distribution_identity "$pin"; then
        echo "The configured Developer ID Application identity is unavailable. The release was not replaced." >&2
        return 1
    fi
    printf '%s\n' "$pin"
}

# Explicit inside-out order. Preserve only Sparkle's existing downloader
# entitlements. See https://sparkle-project.org/documentation/sandboxing/
coset_distribution_components() {
    local app=$1 action=$2 framework="$1/Contents/Frameworks/Sparkle.framework" nested
    nested="$framework/Versions/B"
    "$action" "$nested/XPCServices/Installer.xpc" || return 1
    "$action" "$nested/XPCServices/Downloader.xpc" --preserve-metadata=entitlements || return 1
    "$action" "$nested/Autoupdate" || return 1
    "$action" "$nested/Updater.app" || return 1
    "$action" "$framework" || return 1
    "$action" "$app/Contents/Helpers/coset" || return 1
    if [[ -e "$app/Contents/Helpers/coset-tex" ]]; then
        "$action" "$app/Contents/Helpers/coset-tex" || return 1
    fi
    "$action" "$app"
}

coset_sign_component() {
    local path=$1
    shift
    [[ "$distribution_identity" =~ ^[0-9A-Fa-f]{40}$ ]] || return 1
    /usr/bin/codesign --force --sign "$distribution_identity" --timestamp --options runtime "$@" "$path"
}

coset_verify_component() {
    local path=$1 arch details
    [[ "$distribution_identity" =~ ^[0-9A-Fa-f]{40}$ ]] || return 1
    /usr/bin/codesign --verify --strict --all-architectures \
        -R="anchor apple generic and certificate leaf = H\"$distribution_identity\"" "$path" || return 1
    for arch in arm64 x86_64; do
        details=$(/usr/bin/codesign --display --verbose=4 --arch "$arch" "$path" 2>&1) || return 1
        if ! grep -Eq '^CodeDirectory .*flags=0x[[:xdigit:]]+\([^)]*runtime[,)]' <<<"$details" ||
            ! grep -q '^Timestamp=' <<<"$details" ||
            ! grep -q '^Authority=Developer ID Application:' <<<"$details"; then
            echo "Missing Developer ID, secure timestamp or hardened runtime for $path ($arch)." >&2
            return 1
        fi
    done
}

coset_verify_distribution() {
    local app=$1 info="$1/Contents/Info.plist" key
    [[ -d "$app" && ! -L "$app" && -f "$info" ]] || return 1
    for key in CFBundleIdentifier SUFeedURL SUPublicEDKey SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
        local current expected
        current=$(/usr/libexec/PlistBuddy -c "Print :$key" "$info") || return 1
        expected=$(/usr/libexec/PlistBuddy -c "Print :$key" mac/Info.plist) || return 1
        [[ "$current" == "$expected" ]] || { echo "Unexpected release setting $key." >&2; return 1; }
    done
    /usr/bin/codesign --verify --deep --strict --all-architectures "$app" || return 1
    coset_distribution_components "$app" coset_verify_component || return 1
    if [[ "${2:-}" == stapled ]]; then
        /usr/bin/xcrun stapler validate "$app" || return 1
        /usr/sbin/spctl --assess --type execute "$app" || return 1
    fi
}
