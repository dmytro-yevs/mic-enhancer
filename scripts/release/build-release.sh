#!/usr/bin/env bash
# build-release.sh - build the release archive from a clean checkout.
#
#   scripts/release/build-release.sh <version>      (or: make release VERSION=<version>)
#
# Produces, in dist/:
#   MicEnhancer-v<version>-macos-arm64.zip          the release asset:
#       Mic Enhancer.app                            ad-hoc signed, model bundled
#       MicEnhancerDriver.pkg                       unsigned component package
#   Both bundles carry LICENSE.md and THIRD_PARTY_NOTICES.md in Contents/Resources.
#   MicEnhancer-v<version>-macos-arm64.zip.sha256
#   mic-enhancer.rb                                 the cask stamped for this archive
#
# Everything is ad-hoc signed. Users' machines re-sign the app with a local
# certificate at install time (packaging/macos/selfsign.sh); the driver keeps
# its ad-hoc signature, which coreaudiod accepts.
set -euo pipefail

VERSION="${1:-}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: $0 <MAJOR.MINOR.PATCH>   (got: '${VERSION}')" >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

for tool in xcodegen xcodebuild cmake cargo jq pkgbuild ditto codesign otool shasum; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool is required" >&2; exit 1; }
done

DIST="$REPO_ROOT/dist"
WORK="$DIST/build"
STAGE="$DIST/stage"
APP_NAME="Mic Enhancer.app"
PKG_NAME="MicEnhancerDriver.pkg"
ARCHIVE="$DIST/MicEnhancer-v${VERSION}-macos-arm64.zip"

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }

rm -rf "$DIST"
mkdir -p "$WORK" "$STAGE"

step "Vendor dependencies and the DeepFilterNet C library"
scripts/bootstrap.sh

step "Engine"
cmake -S engine -B engine/build
cmake --build engine/build --target voicechain

step "Driver ${VERSION}"
cmake -S driver -B "$WORK/driver" -DDRIVER_VERSION="$VERSION" -DCODESIGN_ID=- \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build "$WORK/driver" --target MicEnhancer
DRIVER="$WORK/driver/MicEnhancer.driver"

step "App ${VERSION}"
(cd app && xcodegen generate)
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO: no get-task-allow in a release build.
xcodebuild -project app/MicEnhancer.xcodeproj -scheme MicEnhancer -configuration Release \
    -derivedDataPath "$WORK/app" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$VERSION" \
    clean build
APP="$WORK/app/Build/Products/Release/$APP_NAME"

step "License notices"
NOTICES="$WORK/THIRD_PARTY_NOTICES.md"
scripts/release/third-party-notices.sh "$NOTICES"
# Added after the build, so both bundles are signed again (still ad-hoc).
for bundle in "$APP" "$DRIVER"; do
    mkdir -p "$bundle/Contents/Resources"
    cp LICENSE.md "$NOTICES" "$bundle/Contents/Resources/"
done
codesign --force --sign - --preserve-metadata=identifier,entitlements "$APP"
codesign --force --sign - --preserve-metadata=identifier "$DRIVER"

step "Check the app bundle"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
[[ "$(plist CFBundleIdentifier)" == "dev.micenhancer.app" ]] || fail "unexpected bundle identifier"
[[ "$(plist CFBundleShortVersionString)" == "$VERSION" ]] || fail "CFBundleShortVersionString is not $VERSION"
[[ "$(plist CFBundleVersion)" == "$VERSION" ]] || fail "CFBundleVersion is not $VERSION"
MODEL="$APP/Contents/Resources/DeepFilterNet3_onnx.tar.gz"
[[ -f "$MODEL" ]] || fail "the DeepFilterNet model is missing from the bundle"
gzip -t "$MODEL" || fail "the bundled DeepFilterNet model is not a valid gzip archive"
[[ -f "$APP/Contents/Resources/selfsign.sh" ]] || fail "selfsign.sh is missing from the bundle"
[[ "$(lipo -archs "$APP/Contents/MacOS/Mic Enhancer")" == "arm64" ]] || fail "the app is not arm64"
[[ "$(lipo -archs "$DRIVER/Contents/MacOS/MicEnhancer")" == "arm64" ]] || fail "the driver is not arm64"
# The cask requires macOS 14; a binary built for a newer minimum would not load there.
minos() { otool -l "$1" | awk '/LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }'; }
[[ "$(minos "$APP/Contents/MacOS/Mic Enhancer")" == "14.0" ]] || fail "the app's minimum macOS is not 14.0"
[[ "$(minos "$DRIVER/Contents/MacOS/MicEnhancer")" == "14.0" ]] || fail "the driver's minimum macOS is not 14.0"
for bundle in "$APP" "$DRIVER"; do
    for notice in LICENSE.md THIRD_PARTY_NOTICES.md; do
        [[ -s "$bundle/Contents/Resources/$notice" ]] || fail "$notice is missing from $(basename "$bundle")"
    done
done
codesign --verify --strict "$APP" || fail "the app signature does not verify"
[[ "$(codesign -dv "$APP" 2>&1)" == *$'\nSignature=adhoc'* ]] || fail "the app is not ad-hoc signed"
codesign --verify --strict "$DRIVER" || fail "the driver signature does not verify"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DRIVER/Contents/Info.plist")" == "$VERSION" ]] \
    || fail "the driver version is not $VERSION"

step "Driver package"
PKGROOT="$WORK/pkgroot"
PKGSCRIPTS="$WORK/driver-scripts"
mkdir -p "$PKGROOT"
# No extended attributes from this machine in the package (they would become
# ._* AppleDouble entries).
ditto --norsrc --noextattr --noacl "$DRIVER" "$PKGROOT/MicEnhancer.driver"
ditto --norsrc --noextattr --noacl packaging/macos/driver-scripts "$PKGSCRIPTS"
# Not relocatable: otherwise Installer would "upgrade" a copy of the bundle it
# finds elsewhere on disk (such as driver/build) instead of installing into
# /Library/Audio/Plug-Ins/HAL.
# Not version checked: otherwise Installer skips the payload when a bundle with
# a higher CFBundleVersion is already installed (for example a source build),
# while the preinstall script has already removed it, leaving no driver.
COMPONENTS="$WORK/components.plist"
pkgbuild --analyze --root "$PKGROOT" "$COMPONENTS" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$COMPONENTS"
plutil -replace 0.BundleIsVersionChecked -bool NO "$COMPONENTS"
COPYFILE_DISABLE=1 pkgbuild --root "$PKGROOT" \
    --component-plist "$COMPONENTS" \
    --identifier dev.micenhancer.driver \
    --version "$VERSION" \
    --install-location /Library/Audio/Plug-Ins/HAL \
    --scripts "$PKGSCRIPTS" \
    --ownership recommended \
    "$STAGE/$PKG_NAME"

step "Archive"
ditto "$APP" "$STAGE/$APP_NAME"
# --norsrc --noextattr: no resource forks, quarantine or provenance attributes
# from this machine; the signatures live in the files themselves.
ditto -c -k --norsrc --noextattr --noacl "$STAGE" "$ARCHIVE"
SHA256="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256" "$(basename "$ARCHIVE")" > "$ARCHIVE.sha256"

step "Cask"
scripts/release/gen-cask.sh "$VERSION" "$SHA256" --out "$DIST"

step "Done"
echo "archive  $ARCHIVE"
echo "sha256   $SHA256"
