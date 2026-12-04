#!/bin/bash
# create-zip.sh — ZIP для передачи DownDone знакомым.
#
# Используется ditto: сохраняет права, расширенные атрибуты и структуру
# .app-бандла корректнее, чем обычный zip. Quarantine-атрибуты у файлов
# пользователя не затрагиваются.
#
# Требуется подготовленный dist/DownDone.app (scripts/build-dist.sh).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

APP="dist/DownDone.app"
[[ -d "$APP" ]] || { echo "dist/DownDone.app не найден. Сначала: scripts/build-dist.sh"; exit 1; }

BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 1.0)"
VERSION="$(python3 scripts/release_version.py --version "$BUNDLE_VERSION" --public)"
ZIP="dist/DownDone-$VERSION-arm64.zip"

codesign --verify --strict "$APP" || { echo "Подпись .app не прошла проверку"; exit 1; }

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "Готово: $REPO_ROOT/$ZIP"
shasum -a 256 "$ZIP"

# Получателю: распаковать, перенести DownDone.app в Applications.
# Приложение подписано ad-hoc (без Developer ID/notarization), поэтому
# при первом запуске macOS потребует подтвердить открытие:
# правый клик по DownDone.app → «Открыть» → «Открыть»,
# либо Системные настройки → Конфиденциальность и безопасность.
