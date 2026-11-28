#!/bin/bash
# create-dmg.sh — формирование DMG для распространения DownDone.
#
# Содержимое образа:
#   - DownDone.app
#   - символическая ссылка на /Applications
#
# Установщик .pkg не используется: пользователь копирует приложение перетаскиванием.
# Требуется подготовленный dist/DownDone.app (scripts/build-dist.sh).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

DIST_DIR="$REPO_ROOT/dist"
APP="$DIST_DIR/DownDone.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 1.0)"
VOLNAME="DownDone"
DMG="$DIST_DIR/DownDone-$VERSION-arm64.dmg"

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

say "Подготовка содержимого DMG (v$VERSION)"
STAGING="$(mktemp -d)/DownDone"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/DownDone.app"
ln -s /Applications "$STAGING/Applications"
ls -la "$STAGING"

say "Создание DMG"
rm -f "$DMG"
hdiutil create \
    -volname "$VOLNAME" \
    -srcfolder "$STAGING" \
    -format UDZO \
    -ov \
    "$DMG" | tail -2

say "Проверка DMG"
hdiutil verify "$DMG" | tail -1
echo "----------------------------------------------------------------"
echo "Готово: $DMG"
hdiutil imageinfo "$DMG" | grep -E "Format:|Size Information" || true

# NOTARIZATION: когда появится сертификат и профиль notarytool:
#   xcrun notarytool submit "$DMG" --keychain-profile <profile> --wait
#   xcrun stapler staple "$DMG"
# До этого тестовые сборки распространяются с ad-hoc подписью:
# запуск стороннего приложения требует правый клик → «Открыть»
# или подтверждение в Системных настройках. Gatekeeper не отключается.
