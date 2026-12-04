#!/bin/bash
# Package a CI-built app. Signed publication requires the existing Sparkle EdDSA
# key on stdin to generate_appcast, never a Keychain lookup or a key in argv.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?Usage: package-macos-release.sh RELEASE_TAG [--build-only]}"
BUILD_ONLY=false
if [[ "${2:-}" == --build-only && $# == 2 ]]; then
    BUILD_ONLY=true
elif [[ $# != 1 ]]; then
    echo 'Usage: package-macos-release.sh RELEASE_TAG [--build-only]' >&2
    exit 1
fi
VERSION_INFO="$(python3 scripts/release_version.py --check-tag "$TAG")"
read -r BUNDLE_VERSION BUILD <<< "$VERSION_INFO"
VERSION="${TAG#v}"
APP=dist/DownDone.app
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" == "$BUNDLE_VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" == "$BUILD" ]]
codesign --verify --deep --strict "$APP"
[[ "$(lipo -archs "$APP/Contents/MacOS/DownDone")" == arm64 ]]
for helper in rclone aria2c yt-dlp ffmpeg ffprobe qjs; do
    [[ -x "$APP/Contents/Helpers/$helper" ]] || { echo "Missing bundled helper: $helper" >&2; exit 1; }
done
for dylib in libssl.4.dylib libcrypto.4.dylib libssh2.1.dylib libcares.2.dylib libsqlite3.dylib libintl.8.dylib; do
    [[ -f "$APP/Contents/Frameworks/$dylib" ]] || { echo "Missing bundled aria2 dylib: $dylib" >&2; exit 1; }
done
mkdir -p release-assets
[[ -z "$(ls -A release-assets)" ]] || { echo 'release-assets must be empty; refusing to mix releases' >&2; exit 1; }
ZIP="release-assets/DownDone-${VERSION}-arm64.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [[ "$BUILD_ONLY" == false ]]; then
    [[ -n "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]] || { echo 'SPARKLE_EDDSA_PRIVATE_KEY is missing' >&2; exit 1; }
    if [[ -n "${RUNNER_TEMP:-}" ]]; then
        for base in "$RUNNER_TEMP"/downdone-delta-bases/DownDone-*-arm64.zip; do
            [[ -f "$base" ]] || continue
            cp -n "$base" release-assets/
        done
    fi
    # No shell tracing; pipe the masked environment secret directly into Sparkle.
    printf '%s\n' "$SPARKLE_EDDSA_PRIVATE_KEY" | \
        build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast \
        --ed-key-file - --versions "$BUILD" --maximum-deltas 3 \
        --download-url-prefix "https://github.com/${GITHUB_REPOSITORY:-nedkovsky/downdone}/releases/download/$TAG/" \
        release-assets
    for archive in release-assets/DownDone-*-arm64.zip; do
        if [[ "$archive" != "$ZIP" ]]; then rm -- "$archive"; fi
    done
    python3 scripts/verify-macos-appcast.py "$TAG" release-assets --set-display-version
fi
# generate_appcast scans DMGs too; add the installer only after it has scanned the ZIP.
bash scripts/create-dmg.sh
cp "dist/DownDone-${VERSION}-arm64.dmg" release-assets/DownDone-macOS-arm64.dmg
if [[ "$BUILD_ONLY" == true ]]; then
    echo 'Build-only: ZIP/DMG verified; appcast signing skipped, no Sparkle secret required.'
fi
