#!/bin/bash
# selfsign.sh - de-quarantine and re-sign Mic Enhancer.app on the user's machine.
#
#   Usage: /bin/bash selfsign.sh <path-to-Mic Enhancer.app>
#
# This ships INSIDE the bundle, at Contents/Resources/selfsign.sh, and is run by
# the Homebrew cask's postflight. It is not a release script: it runs on the
# machine that installed the app, as that machine's user, with no Apple account
# and no credential of any kind.
#
# Written for /bin/bash, which on macOS is 3.2: no associative arrays, no
# mapfile, and every possibly-empty array expansion guarded for `set -u`.
#
# ---------------------------------------------------------------------------
# What it is for
# ---------------------------------------------------------------------------
# Two jobs, in this order, because the order matters:
#
#   1. Remove com.apple.quarantine, which Homebrew applies to everything it
#      downloads and which `--no-quarantine` no longer suppresses. Removing
#      extended attributes can break a seal that covers them, so it happens
#      BEFORE signing, not after. Only this bundle is touched.
#
#   2. Re-sign the bundle with a per-machine self-signed certificate, generated
#      once here and kept in a dedicated keychain in the app's support folder.
#
# macOS records a privacy (TCC) grant such as Microphone against the app's
# designated code requirement. For an ad-hoc signature that requirement is a
# cdhash, which changes on every build, so every update asks for the
# permission again. With a stable certificate the requirement names the
# bundle identifier and the certificate, which do not change, so a grant given
# once survives every later update signed on this machine.
#
# ---------------------------------------------------------------------------
# The contract with Homebrew
# ---------------------------------------------------------------------------
# The cask runs this as a must-succeed step: a non-zero exit aborts the
# install instead of accepting a build that would lose the grant.
#
#   exit 0  - the bundle is signed with the local signing identity.
#   exit 1  - stable signing failed.
#   exit 2  - called wrongly, or on the wrong platform.
#
# Homebrew 7 runs cask steps in a sandbox with a temporary HOME and no read
# access to the real home except the paths the cask declares writable. The
# account home is therefore taken from the user database, not from $HOME, and
# every `security` call runs with a disposable HOME so the user's keychain
# search list is never read or changed.
#
# MIC_ENHANCER_SUPPORT_DIR overrides the support folder (tests only).
set -uo pipefail

CERT_CN="Mic Enhancer Local Signing"
BUNDLE_ID="dev.micenhancer.app"
CERT_DAYS=3650

APP="${1:-}"
if [ -z "$APP" ]; then
    echo "ERROR: usage: /bin/bash selfsign.sh <path-to-Mic Enhancer.app>" >&2
    exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: selfsign.sh runs on macOS only (this host is $(uname -s))." >&2
    exit 2
fi
if [ ! -d "$APP" ]; then
    echo "ERROR: no bundle at ${APP}" >&2
    exit 2
fi
for tool in /usr/bin/codesign /usr/bin/security /usr/bin/openssl /usr/bin/xattr /usr/bin/id; do
    if [ ! -x "$tool" ]; then
        echo "ERROR: ${tool} is missing; cannot continue." >&2
        exit 2
    fi
done

# The real account home: field 9 of the passwd entry. $HOME is temporary under
# Homebrew's sandbox, and a signing identity kept there would be lost after
# every install, which is the failure this script exists to prevent.
ACCOUNT_HOME="$(/usr/bin/id -P | /usr/bin/cut -d: -f9)"
case "$ACCOUNT_HOME" in
    /*) ;;
    *) echo "ERROR: could not determine the account home directory." >&2; exit 2 ;;
esac

# Nothing shown to the user may contain a path that discloses the username.
say() {
    local message="$*"
    printf '%s\n' "${message//${ACCOUNT_HOME}/\~}" >&2
}

DATA_DIR="${MIC_ENHANCER_SUPPORT_DIR:-${ACCOUNT_HOME}/Library/Application Support/${BUNDLE_ID}}"
case "$DATA_DIR" in
    /*) ;;
    *) say "ERROR: the support directory must be absolute."; exit 2 ;;
esac
SUPPORT="${DATA_DIR}/signing"
KEYCHAIN_STEM="${SUPPORT}/signing.keychain"
PASSFILE="${SUPPORT}/keychain-password"
FINGERPRINT_FILE="${SUPPORT}/certificate-sha1"

# ---------------------------------------------------------------------------
# 1. De-quarantine
# ---------------------------------------------------------------------------
# `xattr -dr` exits non-zero when a file in the tree does not carry the
# attribute, which is the normal case for most files in a bundle.
/usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 2. A disposable HOME for the security tools
# ---------------------------------------------------------------------------
mkdir -p "$SUPPORT" || { say "ERROR: cannot create ${SUPPORT}"; exit 1; }
chmod 700 "$DATA_DIR" "$SUPPORT" 2>/dev/null || true
SECURITY_HOME="$(mktemp -d "${SUPPORT}/.home.XXXXXX")" || { say "ERROR: cannot create a temporary directory"; exit 1; }
trap 'rm -rf "$SECURITY_HOME"' EXIT
mkdir -p "${SECURITY_HOME}/Library/Preferences" "${SECURITY_HOME}/Library/Keychains" || exit 1
export HOME="$SECURITY_HOME"

# ---------------------------------------------------------------------------
# 3. The keychain and the certificate
# ---------------------------------------------------------------------------
# A dedicated keychain rather than the login keychain, because this has to be
# non-interactive: a key in the login keychain makes codesign show a "wants to
# use a key in your keychain" dialog, and suppressing it needs the login
# password. A keychain created here has a generated password, so
# `set-key-partition-list` works and nothing ever prompts.
#
# The cost: the password is a file readable by this user, so any process
# running as this user can sign code with this identity. The private key is
# imported non-extractable and never leaves the machine.

resolve_keychain_path() {
    # `security create-keychain` appends -db on current macOS but did not always.
    local candidate
    for candidate in "${KEYCHAIN_STEM}-db" "${KEYCHAIN_STEM}"; do
        if [ -f "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

create_keychain() {
    local password kc
    password="$(/usr/bin/openssl rand -base64 32 | tr -d '\n')" || return 1
    /usr/bin/security create-keychain -p "$password" "$KEYCHAIN_STEM" >/dev/null 2>&1 || return 1
    kc="$(resolve_keychain_path)" || return 1
    # No auto-lock timeout and no lock on sleep: a locked keychain would fail a
    # later upgrade.
    /usr/bin/security set-keychain-settings "$kc" >/dev/null 2>&1 || true
    ( umask 077; printf '%s' "$password" > "$PASSFILE" ) || return 1
    return 0
}

# Prints the SHA-1 of the signing identity, or nothing. Falls back to listings
# without the code-signing policy so that an untrusted self-signed identity is
# still found and reused rather than regenerated on every install.
find_identity_sha1() {
    local kc="$1"
    local listing sha1 args
    for args in "-v -p codesigning" "-v" ""; do
        # shellcheck disable=SC2086
        listing="$(/usr/bin/security find-identity $args "$kc" 2>/dev/null)"
        sha1="$(printf '%s\n' "$listing" | /usr/bin/awk -v cn="$CERT_CN" '
            index($0, cn) { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{40}$/) { print $i; exit } }')"
        if [ -n "$sha1" ]; then
            printf '%s' "$sha1"
            return 0
        fi
    done
    return 1
}

certificate_still_valid() {
    local kc="$1"
    /usr/bin/security find-certificate -c "$CERT_CN" -p "$kc" 2>/dev/null \
        | /usr/bin/openssl x509 -noout -checkend 86400 >/dev/null 2>&1
}

# Deletes every identity and certificate named CERT_CN from the keychain, so a
# replacement is the only one that the lookups above can find.
remove_identities() {
    local kc="$1"
    local sha1 i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        sha1="$(find_identity_sha1 "$kc")" || break
        /usr/bin/security delete-identity -Z "$sha1" "$kc" >/dev/null 2>&1 || break
    done
    for i in 1 2 3 4 5 6 7 8 9 10; do
        /usr/bin/security delete-certificate -c "$CERT_CN" "$kc" >/dev/null 2>&1 || break
    done
    return 0
}

generate_certificate() {
    local kc="$1"
    local password="$2"
    local tmp status
    tmp="$(mktemp -d "${SUPPORT}/.certificate.XXXXXX")" || return 1
    chmod 700 "$tmp"
    generate_certificate_inner "$kc" "$password" "$tmp"
    status=$?
    rm -rf "$tmp"
    return $status
}

generate_certificate_inner() {
    local kc="$1"
    local password="$2"
    local tmp="$3"
    local p12pass

    # A config file rather than `-addext`: macOS ships LibreSSL, whose -addext
    # support varies by release. Organization is set so that the generated
    # designated requirement pins this certificate as the root.
    cat > "${tmp}/openssl.cnf" <<EOF
[req]
distinguished_name = dn
prompt             = no
x509_extensions    = v3

[dn]
CN = ${CERT_CN}
O  = ${CERT_CN}

[v3]
basicConstraints     = critical,CA:false
keyUsage             = critical,digitalSignature
extendedKeyUsage     = critical,codeSigning
subjectKeyIdentifier = hash
EOF

    # /usr/bin/openssl explicitly: a Homebrew OpenSSL 3 on PATH writes PKCS#12
    # that `security import` may refuse.
    /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days "$CERT_DAYS" -nodes \
        -config "${tmp}/openssl.cnf" \
        -keyout "${tmp}/key.pem" -out "${tmp}/cert.pem" >/dev/null 2>&1 || return 1

    p12pass="$(/usr/bin/openssl rand -base64 24 | tr -d '\n')" || return 1
    /usr/bin/openssl pkcs12 -export \
        -inkey "${tmp}/key.pem" -in "${tmp}/cert.pem" \
        -name "$CERT_CN" -out "${tmp}/identity.p12" \
        -passout "pass:${p12pass}" >/dev/null 2>&1 || return 1

    # -x: the private key cannot be exported. -T: only codesign may use it.
    /usr/bin/security import "${tmp}/identity.p12" \
        -k "$kc" -f pkcs12 -P "$p12pass" -x -T /usr/bin/codesign \
        >/dev/null 2>&1 || return 1

    # Without this macOS prompts the first time codesign touches the key.
    /usr/bin/security set-key-partition-list \
        -S apple-tool:,apple:,codesign: -s -k "$password" "$kc" \
        >/dev/null 2>&1 || return 1
    return 0
}

# Prints the identity SHA-1 on line 1 and the keychain path on line 2.
ensure_identity() {
    local kc password sha1
    kc="$(resolve_keychain_path)" || kc=""
    if [ -z "$kc" ] || [ ! -s "$PASSFILE" ]; then
        # No keychain, or one that can no longer be unlocked: start over.
        if [ -n "$kc" ]; then
            /usr/bin/security delete-keychain "$kc" >/dev/null 2>&1 || rm -f "$kc"
        fi
        rm -f "$PASSFILE"
        create_keychain || return 1
        kc="$(resolve_keychain_path)" || return 1
    fi

    password="$(cat "$PASSFILE")" || return 1
    /usr/bin/security unlock-keychain -p "$password" "$kc" >/dev/null 2>&1 || return 1

    sha1="$(find_identity_sha1 "$kc")" || sha1=""
    if [ -n "$sha1" ] && ! certificate_still_valid "$kc"; then
        say "Mic Enhancer: the local signing certificate has expired; generating a new one."
        say "              macOS will ask again for microphone access."
        remove_identities "$kc"
        sha1=""
    fi

    if [ -z "$sha1" ]; then
        generate_certificate "$kc" "$password" || return 1
        sha1="$(find_identity_sha1 "$kc")" || return 1
        [ -n "$sha1" ] || return 1
    fi

    printf '%s\n%s\n' "$sha1" "$kc"
    return 0
}

# ---------------------------------------------------------------------------
# 4. Signing
# ---------------------------------------------------------------------------
# The bundle has a single executable and no nested code, so no `--deep`.
# `--identifier` pins the identifier clause of the designated requirement.
# `--timestamp=none`: a secure timestamp needs Apple's server and would make an
# offline install fail. Hardened runtime stays off, as in the release build:
# with it, microphone capture would also need the audio-input entitlement.
sign_bundle() {
    local identity="$1"
    local keychain="$2"
    # codesign needs the keychain on the search list even with --keychain. The
    # list lives in the disposable HOME set above.
    /usr/bin/security list-keychains -d user -s "$keychain" || return 1
    /usr/bin/codesign --force --sign "$identity" \
        --identifier "$BUNDLE_ID" \
        --timestamp=none \
        --preserve-metadata=entitlements \
        --keychain "$keychain" \
        "$APP" 2>&1 || return 1
    /usr/bin/codesign --verify --strict "$APP" 2>&1 || return 1
    return 0
}

signing_failed() {
    say "ERROR: Mic Enhancer could not be signed with its local signing identity - $1."
    say "       Installation stopped so that macOS keeps the microphone permission."
    exit 1
}

IDENTITY_INFO="$(ensure_identity)" \
    || signing_failed "the signing certificate could not be created or unlocked"
IDENTITY_SHA1="$(printf '%s\n' "$IDENTITY_INFO" | sed -n 1p)"
KEYCHAIN="$(printf '%s\n' "$IDENTITY_INFO" | sed -n 2p)"
if [ -z "$IDENTITY_SHA1" ] || [ -z "$KEYCHAIN" ]; then
    signing_failed "the signing certificate was not found after being created"
fi

# Sign by SHA-1 rather than by name: unambiguous, and it skips the name lookup
# that may decline an identity whose root is untrusted.
SIGN_OUTPUT="$(sign_bundle "$IDENTITY_SHA1" "$KEYCHAIN")" || {
    say "$SIGN_OUTPUT"
    signing_failed "codesign rejected the certificate"
}

# A changed certificate means macOS sees a different app; say so.
PREVIOUS_SHA1=""
if [ -f "$FINGERPRINT_FILE" ]; then
    PREVIOUS_SHA1="$(cat "$FINGERPRINT_FILE" 2>/dev/null)" || PREVIOUS_SHA1=""
fi
if [ -n "$PREVIOUS_SHA1" ] && [ "$PREVIOUS_SHA1" != "$IDENTITY_SHA1" ]; then
    say "Mic Enhancer: the local signing certificate changed, so macOS treats this as a"
    say "              different app. Microphone access must be granted again."
fi
( umask 077; printf '%s' "$IDENTITY_SHA1" > "$FINGERPRINT_FILE" ) || true

exit 0
