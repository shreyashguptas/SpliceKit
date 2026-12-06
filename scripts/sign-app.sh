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
# find-identity does not always know: a certificate Apple has revoked can be listed
# as valid, with no CSSMERR_ mark, until something asks Apple. So each candidate is
# also checked online (OCSP) before it is used, and one Apple reports revoked is
# skipped. Offline, or with no answer within 10 s, that check cannot answer and the
# certificate is used.
#
# SPLICEKIT_SIGN_IDENTITY overrides the choice: a SHA-1 hash or name, or "-" for an
# ad-hoc signature.
#
# Usage: scripts/sign-app.sh <patched app> [entitlements.plist]
#        scripts/sign-app.sh --pick-identity   (reads find-identity output on stdin)
#        scripts/sign-app.sh --list-identities (the same, every candidate in order)
#        scripts/sign-app.sh --is-revoked <SHA-1>  (exit 0 when Apple reports it revoked)

set -u

# Every candidate identity, best first: Apple Development identities, then Developer
# ID, then any other codesigning identity; nothing when there is none. Skips every
# identity that find-identity marks with a CSSMERR_ status (revoked, expired,
# untrusted), and lists each hash once.
list_sign_identities() {
    awk '
        !/^ *[0-9]+\) [0-9A-F]+ "/ { next }
        /CSSMERR_/ { next }
        seen[$2]++ { next }
        /"Apple Development:/ { dev[nd++] = $2; next }
        /"Developer ID Application:/ { devid[ni++] = $2; next }
        { other[no++] = $2 }
        END {
            for (i = 0; i < nd; i++) print dev[i];
            for (i = 0; i < ni; i++) print devid[i];
            for (i = 0; i < no; i++) print other[i];
        }'
}

# The best candidate: the first one list_sign_identities gives.
pick_sign_identity() {
    list_sign_identities | head -n 1
}

# Run a command, killing it after $1 seconds; its output goes to stdout. macOS has no
# timeout(1). A killed command reports nothing, so the caller reads it as "not revoked".
run_with_timeout() {
    local seconds="$1" pid watcher rc
    shift
    "$@" &
    pid=$!
    ( sleep "$seconds"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
    watcher=$!
    wait "$pid" 2>/dev/null
    rc=$?
    kill "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
    return $rc
}

# True (0) when Apple's OCSP responder reports the certificate with this SHA-1 hash
# revoked. Anything else -- not revoked, offline, no answer within 10 s, no such
# certificate -- is false.
identity_is_revoked() {
    local hash="$1" tmp out
    tmp="$(mktemp -t splicekit-cert)" || return 1
    /usr/bin/security find-certificate -a -Z -p 2>/dev/null | awk -v h="$hash" '
        /^SHA-1 hash:/ { current = $3 }
        /-----BEGIN CERTIFICATE-----/ { keep = (current == h) }
        keep { print }
        /-----END CERTIFICATE-----/ { if (keep) exit }' > "$tmp"
    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        return 1
    fi
    out="$(run_with_timeout 10 /usr/bin/security verify-cert -c "$tmp" -p codeSign -R ocsp 2>&1)"
    rm -f "$tmp"
    grep -q "CERT_REVOKED" <<<"$out"
}

if [[ "${1:-}" == "--pick-identity" ]]; then
    pick_sign_identity
    exit 0
fi
if [[ "${1:-}" == "--list-identities" ]]; then
    list_sign_identities
    exit 0
fi
if [[ "${1:-}" == "--is-revoked" ]]; then
    identity_is_revoked "${2:?usage: sign-app.sh --is-revoked <SHA-1>}"
    exit $?
fi

APP="${1:?usage: sign-app.sh <patched app> [entitlements.plist]}"
ENTITLEMENTS="${2:-$(cd "$(dirname "$0")/.." && pwd)/patcher/entitlements.plist}"

if [[ ! -d "$APP" ]]; then
    echo "[X] No app at $APP" >&2
    exit 1
fi

# The first candidate Apple does not report revoked; empty when there is none.
detect_sign_identity() {
    local candidate
    while read -r candidate; do
        [[ -n "$candidate" ]] || continue
        if identity_is_revoked "$candidate"; then
            echo "[!] Skipping certificate $candidate: Apple reports it revoked (macOS would move the app to the Trash)" >&2
            continue
        fi
        echo "$candidate"
        return 0
    done < <(/usr/bin/security find-identity -v -p codesigning 2>/dev/null | list_sign_identities)
    return 1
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

if [[ -n "${SPLICEKIT_SIGN_IDENTITY:-}" ]]; then
    IDENTITY="$SPLICEKIT_SIGN_IDENTITY"
    echo "[i] Using signing identity from SPLICEKIT_SIGN_IDENTITY: $IDENTITY"
else
    IDENTITY="$(detect_sign_identity || true)"
    if [[ -n "$IDENTITY" ]]; then
        echo "[i] Using signing identity: $IDENTITY"
    else
        IDENTITY="-"
        echo "[i] Signing ad-hoc (no usable Developer certificate on this Mac; that is expected)"
    fi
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
