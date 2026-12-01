#!/bin/bash
# Package a CI-built app. Signed publication requires the existing Sparkle EdDSA
# key on stdin to generate_appcast, never a Keychain lookup or a key in argv.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?Usage: package-macos-release.sh vX.Y.Z [--build-only]}"
BUILD_ONLY=false
if [[ "${2:-}" == --build-only && $# == 2 ]]; then
    BUILD_ONLY=true
elif [[ $# != 1 ]]; then
    echo 'Usage: package-macos-release.sh vX.Y.Z [--build-only]' >&2
    exit 1
fi
VERSION_INFO="$(python3 scripts/release_version.py --check-tag "$TAG")"
read -r VERSION BUILD <<< "$VERSION_INFO"
APP=dist/DownDone.app
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" == "$VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" == "$BUILD" ]]
codesign --verify --deep --strict "$APP"
[[ "$(lipo -archs "$APP/Contents/MacOS/DownDone")" == arm64 ]]
mkdir -p release-assets
[[ -z "$(ls -A release-assets)" ]] || { echo 'release-assets must be empty; refusing to mix releases' >&2; exit 1; }
ZIP="release-assets/DownDone-${VERSION}-arm64.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [[ "$BUILD_ONLY" == false ]]; then
    [[ -n "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]] || { echo 'SPARKLE_EDDSA_PRIVATE_KEY is missing' >&2; exit 1; }
    # No shell tracing; pipe the masked environment secret directly into Sparkle.
    printf '%s\n' "$SPARKLE_EDDSA_PRIVATE_KEY" | \
        build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast \
        --ed-key-file - --maximum-deltas 0 \
        --download-url-prefix "https://github.com/${GITHUB_REPOSITORY:-nedkovsky/downdone}/releases/download/$TAG/" \
        release-assets
    python3 scripts/verify-macos-appcast.py "$TAG" release-assets
fi
# generate_appcast scans DMGs too; add the installer only after it has scanned the ZIP.
bash scripts/create-dmg.sh
cp "dist/DownDone-${VERSION}-arm64.dmg" release-assets/DownDone-macOS-arm64.dmg
if [[ "$BUILD_ONLY" == true ]]; then
    echo 'Build-only: ZIP/DMG verified; appcast signing skipped, no Sparkle secret required.'
fi
