#!/usr/bin/env bash
# gen-cask.sh - stamp the Homebrew cask with a version and archive checksum.
#
#   scripts/release/gen-cask.sh <version> <sha256> --out <dir>
#
# Reads packaging/homebrew/mic-enhancer.rb, rewrites its `version` and `sha256`
# lines and writes the result to <dir>/mic-enhancer.rb. The release uploads that
# file next to the archive, and the tap's sync workflow copies it from there.
#
# The checked-in cask stays the unstamped template (version 0.0.0, all-zero
# sha256), so a local release build never dirties the tree with a local
# checksum. This script does not commit, push or read a token.
set -euo pipefail

usage() {
    echo "Usage: $0 <version> <sha256> --out <dir>" >&2
    exit 1
}

VERSION="${1:-}"
SHA256="${2:-}"
shift 2 2>/dev/null || usage
[[ -n "$VERSION" && -n "$SHA256" ]] || usage

OUT_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) [[ $# -ge 2 ]] || usage; OUT_DIR="$2"; shift 2 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage ;;
    esac
done
[[ -n "$OUT_DIR" ]] || usage

# The cask's `url` adds the 'v'; "v0.1.0" here would produce "vv0.1.0".
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: version must be MAJOR.MINOR.PATCH without a leading 'v' (got: $VERSION)" >&2
    exit 1
fi
if [[ ! "$SHA256" =~ ^[a-f0-9]{64}$ ]]; then
    echo "ERROR: sha256 must be 64 lowercase hex characters (got: $SHA256)" >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CASK="$REPO_ROOT/packaging/homebrew/mic-enhancer.rb"
[[ -f "$CASK" ]] || { echo "ERROR: $CASK not found" >&2; exit 1; }

mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/mic-enhancer.rb"

# Only the first top-level `version`/`sha256` lines; the words also appear in
# comments, which stay untouched.
awk -v ver="$VERSION" -v sha="$SHA256" '
    !done_version && /^[[:space:]]*version[[:space:]]+"/ {
        sub(/version[[:space:]]+"[^"]*"/, "version \"" ver "\"")
        done_version = 1
        print
        next
    }
    !done_sha && /^[[:space:]]*sha256[[:space:]]+/ {
        sub(/sha256[[:space:]]+.*/, "sha256 \"" sha "\"")
        done_sha = 1
        print
        next
    }
    { print }
' "$CASK" > "$OUT"

# Verify rather than trust: a silently unmodified cask would publish a checksum
# that fails like a corrupted download.
grep -qE "^[[:space:]]*version \"${VERSION}\"$" "$OUT" \
    || { echo "ERROR: failed to rewrite the version line" >&2; exit 1; }
grep -qE "^[[:space:]]*sha256 \"${SHA256}\"$" "$OUT" \
    || { echo "ERROR: failed to rewrite the sha256 line" >&2; exit 1; }

echo "==> $OUT"
echo "    version $VERSION"
echo "    sha256  $SHA256"
