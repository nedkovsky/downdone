#!/bin/bash
# create-dmg.sh — формирование DMG для распространения DownDone.
#
# Содержимое образа:
#   - DownDone.app
#   - символическая ссылка на /Applications
#   - папка README с инструкциями по установке для macOS на 17 языках
#
# Установщик .pkg не используется: пользователь копирует приложение перетаскиванием.
# Для локальной сборки нужны dist/DownDone.app (scripts/build-dist.sh) и dmgbuild:
#   python3 -m venv build/dmg-tools
#   build/dmg-tools/bin/python -m pip install --only-binary=:all: --require-hashes -r scripts/dmg/requirements.txt

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

DIST_DIR="${DOWNDONE_DIST_DIR:-$REPO_ROOT/dist}"
ARCH="${DOWNDONE_ARCH:-arm64}"
APP="$DIST_DIR/DownDone.app"
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 1.0)"
VERSION="$(python3 scripts/release_version.py --version "$BUNDLE_VERSION" --public)"
VOLNAME="DownDone"
DMG="$DIST_DIR/DownDone-$VERSION-$ARCH.dmg"
DMGBUILD="$REPO_ROOT/build/dmg-tools/bin/dmgbuild"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

command -v hdiutil >/dev/null || die "hdiutil не найден"

[[ -d "$APP" ]] || die "$APP не найден. Сначала выполните scripts/build-dist.sh"
[[ -x "$APP/Contents/MacOS/DownDone" ]] || die "Главный исполняемый файл не найден"
if [[ -d "$APP/Contents/Helpers" && -n "$(ls -A "$APP/Contents/Helpers" 2>/dev/null)" ]]; then
    [[ -x "$APP/Contents/Helpers/rclone" ]] || die "Встроенный rclone отсутствует"
    [[ -x "$APP/Contents/Helpers/aria2c" ]] || die "Встроенный aria2c отсутствует"
else
    say "Лёгкая сборка (без встроенных Helpers): компоненты будут загружены после установки"
fi

codesign --verify --strict "$APP" || die "Подпись .app не прошла проверку"

README_DIR="$REPO_ROOT/docs/install/macos"
[[ -d "$README_DIR" ]] || die "Папка с инструкциями по установке не найдена: $README_DIR"
README_COUNT="$(find "$README_DIR" -maxdepth 1 -type f -name '*.txt' | wc -l | tr -d ' ')"
[[ "$README_COUNT" -ge 17 ]] || die "Ожидалось минимум 17 файлов инструкций в $README_DIR, найдено: $README_COUNT"

[[ -x "$DMGBUILD" ]] || die "Установите dmgbuild:
  python3 -m venv build/dmg-tools
  build/dmg-tools/bin/python -m pip install --only-binary=:all: --require-hashes -r scripts/dmg/requirements.txt"

STAGING="$(mktemp -d "$DIST_DIR/.dmg.XXXXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
STAGED_DMG="$STAGING/${DMG##*/}"
# dmgbuild needs absolute paths for whichever app bundle is being packaged.
sed "s|dist/DownDone.app|$APP|g" scripts/dmg/settings.json > "$STAGING/settings.json"

say "Создание DMG с оформлением Finder (v$VERSION)"
"$DMGBUILD" -s "$STAGING/settings.json" "$VOLNAME" "$STAGED_DMG"

say "Проверка DMG"
hdiutil verify "$STAGED_DMG" | tail -1
mv -f "$STAGED_DMG" "$DMG"
echo "----------------------------------------------------------------"
echo "Готово: $DMG"
hdiutil imageinfo "$DMG" | grep -E "Format:|Size Information" || true

# NOTARIZATION: когда появится сертификат и профиль notarytool:
#   xcrun notarytool submit "$DMG" --keychain-profile <profile> --wait
#   xcrun stapler staple "$DMG"
# До этого тестовые сборки распространяются с ad-hoc подписью:
# запуск стороннего приложения требует правый клик → «Открыть»
# или подтверждение в Системных настройках. Gatekeeper не отключается.
