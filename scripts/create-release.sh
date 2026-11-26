#!/bin/bash
# create-release.sh — подготовка релиза DownDone для GitHub Releases + Sparkle 2 appcast.xml.
#
# Что делает:
#   1. Собирает dist/DownDone.app (ad-hoc для open-source или Developer ID через CODESIGN_IDENTITY).
#   2. Упаковывает dist/release/DownDone-<version>-arm64.zip (с сохранением симлинков и XPC Sparkle).
#   3. Генерирует/обновляет dist/release/appcast.xml с EdDSA-подписью (ключ из macOS Keychain)
#      и бинарными дельтами (.delta), если в dist/release/ лежат предыдущие версии .zip.
#   4. Выводит готовую команду публикации на GitHub (или публикует сразу с флагом --publish).
#
# Использование:
#   ./scripts/create-release.sh                # собрать и подготовить dist/release/
#   ./scripts/create-release.sh --publish      # собрать и опубликовать через gh release create
#   RELEASE_SIGN=local ./scripts/create-release.sh  # локальная подпись (для тестов на своём Mac)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

GITHUB_REPO="${GITHUB_REPO:-nedkovsky/downdone}"
RELEASE_DIR="$REPO_ROOT/dist/release"
PUBLISH=0

for arg in "$@"; do
    case "$arg" in
        --publish) PUBLISH=1 ;;
        *) echo "Неизвестный аргумент: $arg" >&2; exit 1 ;;
    esac
done

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

# 1. Сборка dist/DownDone.app
say "1/4. Сборка dist/DownDone.app"
if [[ -z "${CODESIGN_IDENTITY:-}" && -z "${RELEASE_SIGN:-}" ]]; then
    RELEASE_SIGN=adhoc ./scripts/build-dist.sh
else
    ./scripts/build-dist.sh
fi

APP="$REPO_ROOT/dist/DownDone.app"
[[ -d "$APP" ]] || die "$APP не найден"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
TAG="v${VERSION}"
ZIP_NAME="DownDone-${VERSION}-arm64.zip"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

# 2. Упаковка .zip для Sparkle (ditto сохраняет симлинки и Sparkle XPCServices)
say "2/4. Упаковка $ZIP_NAME (версия $VERSION, build $BUILD_NUM)"
mkdir -p "$RELEASE_DIR"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"
ls -lh "$ZIP_PATH"

# 3. Генерация appcast.xml + EdDSA-подпись (+ .delta при наличии прошлых архивов в dist/release/)
say "3/4. Генерация appcast.xml и EdDSA-подпись"
GENERATE_APPCAST="$REPO_ROOT/build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
[[ -x "$GENERATE_APPCAST" ]] || die "generate_appcast не найден: $GENERATE_APPCAST (выполните сборку через xcodebuild)"

DOWNLOAD_PREFIX="https://github.com/${GITHUB_REPO}/releases/download/${TAG}/"
"$GENERATE_APPCAST" \
    --download-url-prefix "$DOWNLOAD_PREFIX" \
    "$RELEASE_DIR"

[[ -f "$RELEASE_DIR/appcast.xml" ]] || die "appcast.xml не создан"
echo "  Готов: $RELEASE_DIR/appcast.xml"

# 4. Подготовка списка файлов текущего релиза
say "4/4. Артефакты для GitHub Release ($TAG)"
ASSETS=("$ZIP_PATH" "$RELEASE_DIR/appcast.xml")
while IFS= read -r delta; do
    ASSETS+=("$delta")
done < <(find "$RELEASE_DIR" -maxdepth 1 -name "*.delta" -newer "$APP" 2>/dev/null || true)

for asset in "${ASSETS[@]}"; do
    echo "  - $asset"
done

if [[ "$PUBLISH" -eq 1 ]]; then
    command -v gh >/dev/null || die "Установите GitHub CLI (brew install gh) для --publish"
    say "Публикация релиза $TAG в $GITHUB_REPO"
    gh release create "$TAG" "${ASSETS[@]}" \
        --repo "$GITHUB_REPO" \
        --title "DownDone $VERSION" \
        --generate-notes
else
    echo
    echo "Для публикации на GitHub выполните:"
    echo "  gh release create $TAG \"${ASSETS[*]}\" --repo $GITHUB_REPO --title \"DownDone $VERSION\" --generate-notes"
    echo
    echo "Подсказка: оставляйте предыдущие .zip в dist/release/, чтобы Sparkle автоматически создавал лёгкие .delta-патчи."
fi
