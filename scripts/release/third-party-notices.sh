#!/usr/bin/env bash
# third-party-notices.sh - write THIRD_PARTY_NOTICES.md for the release build.
#
#   scripts/release/third-party-notices.sh <output-file> [macos|windows]
#
# Collects the license texts of everything a release binary contains that is
# not Mic Enhancer's own code:
#   - DeepFilterNet (the libdf C library and the DeepFilterNet3 model weights)
#   - the Rust crates linked into libdf (from `cargo tree`)
#   - macOS: libASPL, including its Apple sample-code portions
#   - Windows: the Inter font and the .NET runtime
# Needs the vendored sources from the platform's bootstrap script, cargo and jq.
# The Windows build runs it in Git Bash.
# Identical license texts are written once and referenced afterwards.
set -euo pipefail

OUT="${1:?usage: $0 <output-file> [macos|windows]}"
PLATFORM="${2:-macos}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DF="$REPO_ROOT/vendor/DeepFilterNet"
ASPL="$REPO_ROOT/vendor/libASPL"
INTER="$REPO_ROOT/windows/app/Fonts/Inter-LICENSE.txt"
case "$PLATFORM" in
    macos)   TARGET="aarch64-apple-darwin"; needed=("$ASPL/LICENSE" "$ASPL/LICENSE.apple2012" "$ASPL/LICENSE.apple2020") ;;
    windows)
        TARGET="x86_64-pc-windows-msvc"
        DOTNET_LICENSES="$(cygpath -u "${DOTNET_HOME:?set it to the folder of dotnet.exe}")"
        needed=("$INTER" "$DOTNET_LICENSES/LICENSE.txt" "$DOTNET_LICENSES/ThirdPartyNotices.txt")
        ;;
    *) echo "ERROR: unknown platform $PLATFORM" >&2; exit 1 ;;
esac

for f in "$DF/LICENSE-MIT" "$DF/LICENSE-APACHE" "${needed[@]}"; do
    [[ -f "$f" ]] || { echo "ERROR: $f is missing; run the bootstrap script" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SEEN="$TMP/seen"
: > "$SEEN"

# macOS has shasum, Git Bash has sha256sum.
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi; }

# Writes a license file as a fenced block, or a reference to an identical one
# written earlier. $1 = file, $2 = label for later references.
emit_text() {
    local file="$1" label="$2" sum previous
    sum="$(sha256 "$file" | awk '{print $1}')"
    previous="$(awk -v s="$sum" '$1 == s { $1 = ""; sub(/^ /, ""); print; exit }' "$SEEN")"
    if [[ -n "$previous" ]]; then
        printf '%s: same text as %s.\n\n' "$(basename "$file")" "$previous"
        return
    fi
    printf '%s %s\n' "$sum" "$label" >> "$SEEN"
    printf '%s:\n\n````text\n' "$(basename "$file")"
    cat "$file"
    printf '\n````\n\n'
}

(cd "$DF" && cargo metadata --format-version 1 --filter-platform "$TARGET" --locked) > "$TMP/metadata.json"
(cd "$DF" && cargo tree -p deep_filter --no-default-features --features capi -e normal \
    --target "$TARGET" --prefix none --format '{p}' --locked) \
    | tr -d '\r' | sed 's/ (\*)$//' | sort -u > "$TMP/crates"

{
    cat <<'EOF'
# Third-party notices

Mic Enhancer itself is licensed under the PolyForm Noncommercial License 1.0.0
(LICENSE.md). Release builds also contain the third-party code below, each
under its own license.

## DeepFilterNet

The `libdf` C library and the DeepFilterNet3 model weights
(`DeepFilterNet3_onnx.tar.gz`) in the app.
<https://github.com/Rikorose/DeepFilterNet>, licensed under MIT or Apache-2.0.

EOF
    emit_text "$DF/LICENSE-MIT" "DeepFilterNet"
    emit_text "$DF/LICENSE-APACHE" "DeepFilterNet"

    if [[ "$PLATFORM" == macos ]]; then
    cat <<'EOF'
## libASPL

Linked into the MicEnhancer.driver audio plug-in.
<https://github.com/gavv/libASPL>, licensed under MIT. Parts of it are derived
from Apple sample code under the licenses that follow.

EOF
    emit_text "$ASPL/LICENSE" "libASPL"
    emit_text "$ASPL/LICENSE.apple2012" "libASPL"
    emit_text "$ASPL/LICENSE.apple2020" "libASPL"
    else
    cat <<'EOF'
## Inter

The font of the panel. <https://github.com/rsms/inter>, licensed under the SIL
Open Font License 1.1.

EOF
    emit_text "$INTER" "Inter"
    cat <<'EOF'
## .NET runtime

The .NET runtime and Windows Presentation Foundation files next to the app.
<https://github.com/dotnet/dotnet>, licensed under MIT, except these files:
PresentationNative_cor3.dll, wpfgfx_cor3.dll, vcruntime140_cor3.dll and
Microsoft.DiaSymReader.Native.amd64.dll are under the .NET Library License
(<https://dotnet.microsoft.com/dotnet_library_license.htm>), and
D3DCompiler_47_cor3.dll is under the Windows SDK License. See
<https://github.com/dotnet/core/blob/main/license-information-windows.md>.

EOF
    emit_text "$DOTNET_LICENSES/LICENSE.txt" ".NET runtime"
    emit_text "$DOTNET_LICENSES/ThirdPartyNotices.txt" ".NET runtime"
    cat <<'EOF'
## VB-CABLE

Not part of the package. The installer downloads VB-CABLE from its vendor,
VB-Audio Software (<https://www.vb-cable.com>). VB-CABLE is a donationware, all
participations are welcome.

EOF
    fi

    cat <<'EOF'
## Rust crates linked into libdf

EOF
    while read -r name version _; do
        [[ "$name" == "deep_filter" ]] && continue
        version="${version#v}"
        info="$(jq -r --arg n "$name" --arg v "$version" \
            '.packages[] | select(.name == $n and .version == $v)
             | [(.license // "unspecified"), (.repository // ""), .manifest_path, (.authors | join(", "))] | join("\u001f")' \
            "$TMP/metadata.json" | tr -d '\r' | head -n 1)"
        [[ -n "$info" ]] || { echo "ERROR: no metadata for $name $version" >&2; exit 1; }
        IFS=$'\x1f' read -r license repository manifest authors <<< "$info"
        if command -v cygpath >/dev/null 2>&1; then manifest="$(cygpath -u "$manifest")"; fi
        printf '### %s %s\n\nLicense: %s' "$name" "$version" "$license"
        [[ -n "$repository" ]] && printf ' (<%s>)' "$repository"
        printf '\n\n'
        found=0
        while IFS= read -r file; do
            emit_text "$file" "$name $version"
            found=1
        done < <(find "$(dirname "$manifest")" -maxdepth 1 -type f \
                    \( -iname 'LICEN[CS]E*' -o -iname 'COPYING*' -o -iname 'NOTICE*' -o -iname 'UNLICENSE*' \) \
                 | sort)
        if [[ $found -eq 0 ]]; then
            printf 'The crate package ships no license file; the license above applies'
            [[ -n "$authors" ]] && printf ', copyright %s' "$authors"
            printf '.\n\n'
        fi
    done < "$TMP/crates"
} > "$OUT"

echo "wrote $OUT ($(grep -c '^### ' "$OUT") crates)"
