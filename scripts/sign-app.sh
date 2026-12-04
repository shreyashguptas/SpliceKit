#!/bin/bash
#
# Sign a patched Final Cut Pro: SpliceKit's plugin bundles, the SpliceKit
# framework, then the app itself with patcher/entitlements.plist. Used by `make deploy`,
# which `make install` (patcher/patch_fcp.sh) runs too.
#
# Apple's own frameworks and helpers keep their original signatures. Re-signing
# them trips Final Cut Pro's internal integrity checks (ProAppSupport's
# +[PCApp isiMovie], for one) and the app aborts on launch.
#
# Never sign with a revoked certificate. `security find-identity -v` still lists
# one (marked CSSMERR_TP_CERT_REVOKED) when Xcode has replaced it with a new
# certificate of the same name, and macOS treats an app signed with a revoked
# certificate as malware: it refuses to launch it and moves it to the Trash.
#
# Usage: scripts/sign-app.sh <patched app> [entitlements.plist]
#        scripts/sign-app.sh --pick-identity   (reads find-identity output on stdin)

set -u

# An Apple Development identity if there is one, else a Developer ID, else any
# codesigning identity; empty when there is none. Skips every identity that
# find-identity marks with a CSSMERR_ status (revoked, expired, untrusted).
pick_sign_identity() {
    awk '
        !/^ *[0-9]+\) [0-9A-F]+ "/ { next }
        /CSSMERR_/ { next }
        /"Apple Development:/ && dev == "" { dev = $2 }
        /"Developer ID Application:/ && devid == "" { devid = $2 }
        first == "" { first = $2 }
        END {
            if (dev != "") print dev;
            else if (devid != "") print devid;
            else if (first != "") print first;
        }'
}

if [[ "${1:-}" == "--pick-identity" ]]; then
    pick_sign_identity
    exit 0
fi

APP="${1:?usage: sign-app.sh <patched app> [entitlements.plist]}"
ENTITLEMENTS="${2:-$(cd "$(dirname "$0")/.." && pwd)/patcher/entitlements.plist}"

if [[ ! -d "$APP" ]]; then
    echo "[X] No app at $APP" >&2
    exit 1
fi

detect_sign_identity() {
    /usr/bin/security find-identity -v -p codesigning 2>/dev/null | pick_sign_identity
}

sign_all() {
    local identity="$1"

    # Copies made by earlier installs can carry extended attributes that make
    # codesign refuse the bundle ("resource fork, Finder information, or
    # similar detritus not allowed").
    xattr -cr "$APP" 2>/dev/null || true

    local bundle
    # codesign reports "replacing existing signature" for every bundle on every
    # deploy; keep its output for when it fails.
    quiet_codesign() {
        local out
        if ! out="$(codesign "$@" 2>&1)"; then
            printf '%s\n' "$out" >&2
            return 1
        fi
    }
    for bundle in "$APP/Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle" \
                  "$APP/Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"; do
        if [[ -e "$bundle" ]]; then
            quiet_codesign --force --options runtime --sign "$identity" "$bundle" || return 1
        fi
    done
    quiet_codesign --force --options runtime --sign "$identity" \
        "$APP/Contents/Frameworks/SpliceKit.framework" || return 1
    quiet_codesign --force --options runtime --sign "$identity" \
        --entitlements "$ENTITLEMENTS" "$APP" || return 1
}

IDENTITY="$(detect_sign_identity || true)"
if [[ -n "$IDENTITY" ]]; then
    echo "[i] Using signing identity: $IDENTITY"
else
    IDENTITY="-"
    echo "[i] Signing ad-hoc (no Developer ID certificate on this Mac; that is expected)"
fi

if ! sign_all "$IDENTITY"; then
    if [[ "$IDENTITY" == "-" ]]; then
        echo "[X] Signing failed" >&2
        exit 1
    fi
    echo "[!] Developer signing failed; retrying with an ad-hoc signature"
    IDENTITY="-"
    sign_all "-" || { echo "[X] Signing failed" >&2; exit 1; }
fi

# A certificate find-identity did not flag can still turn out revoked or
# untrusted here. Leaving that signature would get the app moved to the Trash
# as malware, so fall back to an ad-hoc signature.
VERIFY_OUT="$(codesign --verify --verbose "$APP" 2>&1)"
if [[ "$IDENTITY" != "-" ]] && grep -q "CSSMERR_" <<<"$VERIFY_OUT"; then
    echo "[!] The certificate $IDENTITY is not trusted ($(grep -o 'CSSMERR_[A-Z_]*' <<<"$VERIFY_OUT" | head -1)); re-signing ad-hoc"
    IDENTITY="-"
    sign_all "-" || { echo "[X] Signing failed" >&2; exit 1; }
    VERIFY_OUT="$(codesign --verify --verbose "$APP" 2>&1)"
fi

# Mixed signatures (Apple's frameworks + ours) can make --verify complain even
# though the app launches, because library validation is disabled; report it.
if grep -qE "valid on disk|satisfies" <<<"$VERIFY_OUT"; then
    echo "[+] Signature valid"
else
    echo "[i] Signature note: $VERIFY_OUT"
fi

if codesign -d --entitlements - "$APP" 2>&1 | grep -q "disable-library-validation"; then
    echo "[+] Entitlements applied (no sandbox, library validation disabled)"
else
    echo "[X] Entitlements not applied correctly" >&2
    exit 1
fi
