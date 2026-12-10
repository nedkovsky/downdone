#!/bin/bash
# package-macos-intel-release.sh — пакетирование Intel-сборки для GitHub Release.
#
# Использование:
#   bash scripts/package-macos-intel-release.sh RELEASE_TAG [--build-only]
#
# Intel-сборка не получает Sparkle-ленту (SUFeedURL удаляется в
# build-macos-intel.sh), поэтому appcast здесь не генерируется: ассеты
# публикуются только как ZIP и DMG для ручной установки.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?Usage: package-macos-intel-release.sh RELEASE_TAG [--build-only]}"
BUILD_ONLY=false
if [[ "${2:-}" == --build-only && $# == 2 ]]; then
    BUILD_ONLY=true
elif [[ $# != 1 ]]; then
    echo 'Usage: package-macos-intel-release.sh RELEASE_TAG [--build-only]' >&2
    exit 1
fi
read -r BUNDLE_VERSION BUILD <<< "$(python3 scripts/release_version.py --check-tag "$TAG")"
VERSION="${TAG#v}"
APP=dist-intel/DownDone.app

fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[[ -d "$APP" ]] || fail "$APP не найден. Сначала выполните scripts/build-macos-intel.sh"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" == "$BUNDLE_VERSION" ]] || fail 'CFBundleShortVersionString не совпадает с тегом'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" == "$BUILD" ]] || fail 'CFBundleVersion не совпадает с тегом'
codesign --verify --deep --strict "$APP" || fail 'Подпись .app не прошла проверку'
[[ "$(lipo -archs "$APP/Contents/MacOS/DownDone")" == x86_64 ]] || fail 'Ожидалась сборка x86_64'
for helper in rclone aria2c yt-dlp ffmpeg ffprobe qjs; do
    [[ -x "$APP/Contents/Helpers/$helper" ]] || fail "Нет встроенного helper: $helper"
done
[[ -f "$APP/Contents/Frameworks/OpenSSL.framework/Versions/A/OpenSSL" ]] || fail 'Нет OpenSSL.framework'
if /usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    fail 'Intel-сборка не должна содержать SUFeedURL (нет Intel-appcast)'
fi

mkdir -p release-assets
[[ -z "$(ls -A release-assets)" ]] || fail 'release-assets должен быть пустым'
ZIP="release-assets/DownDone-${VERSION}-x86_64.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

DOWNDONE_DIST_DIR="$PWD/dist-intel" DOWNDONE_ARCH=x86_64 bash scripts/create-dmg.sh
cp "dist-intel/DownDone-${VERSION}-x86_64.dmg" "release-assets/DownDone-macOS-x86_64.dmg"

echo "Intel-ассеты готовы: $ZIP, release-assets/DownDone-macOS-x86_64.dmg"
if [[ "$BUILD_ONLY" == true ]]; then
    echo 'Build-only: ZIP/DMG проверены, публикация не выполнялась.'
fi
