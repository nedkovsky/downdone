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
#   ./scripts/create-release.sh --version 1.2.3 # build 10203, --build необязателен
#   RELEASE_REPO=owner/repo ./scripts/create-release.sh --version 1.2.3 --build 42
#   ./scripts/create-release.sh --allow-same-build  # разрешить повторный build
#   RELEASE_SIGN=local ./scripts/create-release.sh  # локальная подпись (для тестов на своём Mac)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

RELEASE_REPO="${RELEASE_REPO:-nedkovsky/downdone}"
RELEASE_DIR="$REPO_ROOT/dist/release"
PUBLISH=0
ALLOW_SAME_BUILD=0
VERSION_OVERRIDE=""
BUILD_OVERRIDE=""

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --publish) PUBLISH=1; shift ;;
        --allow-same-build) ALLOW_SAME_BUILD=1; shift ;;
        --version|--build)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 требует значение"
            if [[ "$1" == --version ]]; then VERSION_OVERRIDE="$2"; else BUILD_OVERRIDE="$2"; fi
            shift 2 ;;
        *) die "Неизвестный аргумент: $1" ;;
    esac
done
[[ -z "$BUILD_OVERRIDE" || "$BUILD_OVERRIDE" =~ ^[0-9]+$ ]] || die "--build должен быть целым числом"

BUILD_ARGS=()
[[ -z "$VERSION_OVERRIDE" ]] || BUILD_ARGS+=(--version "$VERSION_OVERRIDE")
[[ -z "$BUILD_OVERRIDE" ]] || BUILD_ARGS+=(--build "$BUILD_OVERRIDE")
VERSION_INFO="$(python3 scripts/release_version.py ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"})"
read -r VERSION_OVERRIDE BUILD_OVERRIDE <<< "$VERSION_INFO"
BUILD_ARGS=(--version "$VERSION_OVERRIDE" --build "$BUILD_OVERRIDE")
if [[ -n "$VERSION_OVERRIDE" || -n "$BUILD_OVERRIDE" ]]; then
    python3 - "$VERSION_OVERRIDE" "$BUILD_OVERRIDE" <<'PYCODE'
from pathlib import Path
import re
import sys

path = Path("DownDone.xcodeproj/project.pbxproj")
text = path.read_text()
for key, value in zip(("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"), sys.argv[1:]):
    if value:
        text, count = re.subn(r"(\b" + key + r"\s*=\s*)[^;]+(?=;)", lambda m: m.group(1) + value, text)
        if not count:
            raise SystemExit(f"{key} not found in {path}")
path.write_text(text)
PYCODE
fi

# 1. Сборка dist/DownDone.app
say "1/4. Сборка dist/DownDone.app"
if [[ -z "${CODESIGN_IDENTITY:-}" && -z "${RELEASE_SIGN:-}" ]]; then
    RELEASE_SIGN=adhoc ./scripts/build-dist.sh ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}
else
    ./scripts/build-dist.sh ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}
fi

APP="$REPO_ROOT/dist/DownDone.app"
[[ -d "$APP" ]] || die "$APP не найден"

BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
VERSION="$(python3 scripts/release_version.py --version "$BUNDLE_VERSION" --public)"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
TAG="v${VERSION}"
ZIP_NAME="DownDone-${VERSION}-arm64.zip"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

# Check the built bundle against every existing appcast entry before replacing artifacts.
if [[ "$ALLOW_SAME_BUILD" -eq 0 && -f "$RELEASE_DIR/appcast.xml" ]]; then
    python3 - "$RELEASE_DIR/appcast.xml" "$BUILD_NUM" <<'PYCODE'
import re
import sys
import xml.etree.ElementTree as ET

path, built = sys.argv[1:]
def version(value):
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", value):
        raise SystemExit(f"Cannot compare build version: {value!r}")
    parts = [int(part) for part in value.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return tuple(parts)

root = ET.parse(path).getroot()
key = "{http://www.andymatuschak.org/xml-namespaces/sparkle}version"
versions = [element.attrib[key] for element in root.iter() if key in element.attrib]
versions += [element.text.strip() for element in root.iter(key) if element.text and element.text.strip()]
if versions:
    highest = max(versions, key=version)
    if version(built) <= version(highest):
        raise SystemExit(f"Built CFBundleVersion {built} must exceed appcast version {highest}; use --allow-same-build to override.")
PYCODE
fi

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

DOWNLOAD_PREFIX="https://github.com/${RELEASE_REPO}/releases/download/${TAG}/"
# Sparkle scans DMGs as well as ZIPs. Keep the site's previous installer outside
# this directory so it cannot duplicate the same app version's update archive.
if [[ -f "$RELEASE_DIR/DownDone-macOS-arm64.dmg" ]]; then
    mkdir -p "$REPO_ROOT/dist/installer-archives"
    mv "$RELEASE_DIR/DownDone-macOS-arm64.dmg" \
        "$REPO_ROOT/dist/installer-archives/DownDone-macOS-arm64-$(date +%s)-$$.dmg"
fi
if [[ -n "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]]; then
    # Never pass a private key as a command argument or fall back to Keychain in CI.
    printf '%s\n' "$SPARKLE_EDDSA_PRIVATE_KEY" | "$GENERATE_APPCAST" \
        --ed-key-file - --download-url-prefix "$DOWNLOAD_PREFIX" "$RELEASE_DIR"
elif [[ "${CI:-}" == true ]]; then
    die "SPARKLE_EDDSA_PRIVATE_KEY is required in CI"
else
    "$GENERATE_APPCAST" --download-url-prefix "$DOWNLOAD_PREFIX" "$RELEASE_DIR"
fi

[[ -f "$RELEASE_DIR/appcast.xml" ]] || die "appcast.xml не создан"
# Publish only the current release; older archives remain available locally for deltas.
python3 - "$RELEASE_DIR/appcast.xml" "$BUILD_NUM" "$VERSION" <<'PYCODE'
import sys
import xml.etree.ElementTree as ET
path, build, version = sys.argv[1:]
namespace = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', namespace)
tree = ET.parse(path)
channel = tree.getroot().find('channel')
for item in list(channel.findall('item')):
    if item.findtext(f'{{{namespace}}}version') != build:
        channel.remove(item)
items = channel.findall('item')
if len(items) != 1:
    raise SystemExit('Expected exactly one current update in appcast.xml')
item = items[0]
display = item.find(f'{{{namespace}}}shortVersionString')
if display is None:
    raise SystemExit('Expected display version in appcast.xml')
title = item.find('title')
if title is not None and title.text == display.text:
    title.text = version
display.text = version
ET.indent(tree, space='    ')
tree.write(path, encoding='utf-8', xml_declaration=True)
PYCODE
echo "  Готов: $RELEASE_DIR/appcast.xml"

./scripts/create-dmg.sh
cp "$REPO_ROOT/dist/DownDone-${VERSION}-arm64.dmg" "$RELEASE_DIR/DownDone-macOS-arm64.dmg"

# 4. Подготовка списка файлов текущего релиза
say "4/4. Артефакты для GitHub Release ($TAG)"
ASSETS=("$ZIP_PATH" "$RELEASE_DIR/appcast.xml" "$RELEASE_DIR/DownDone-macOS-arm64.dmg")
while IFS= read -r delta; do
    ASSETS+=("$delta")
done < <(find "$RELEASE_DIR" -maxdepth 1 -name "*.delta" -newer "$APP" 2>/dev/null || true)

python3 "$REPO_ROOT/scripts/prepare-release-manifest.py" --version "$VERSION" --build "$BUILD_NUM" "${ASSETS[@]}"

for asset in "${ASSETS[@]}"; do
    echo "  - $asset"
done

if [[ "$PUBLISH" -eq 1 ]]; then
    command -v gh >/dev/null || die "Установите GitHub CLI (brew install gh) для --publish"
    # Sparkle clients need anonymous access to the configured feed.
    visibility=$(gh repo view "$RELEASE_REPO" --json visibility --jq .visibility 2>/dev/null || true)
    feed_url=$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)
    http_status=$(curl -L -s -o /dev/null -w '%{http_code}' --max-time 15 "$feed_url" 2>/dev/null || true)
    if [[ "$visibility" == PRIVATE || "$visibility" == INTERNAL || "$http_status" != 200 ]]; then
        echo "ВНИМАНИЕ: Sparkle требует публичный доступ к appcast.xml (репозиторий: ${visibility:-неизвестно}, HTTP: ${http_status:-неизвестно}). Проверьте доступность $feed_url после публикации." >&2
    fi
    say "Публикация релиза $TAG в $RELEASE_REPO"
    gh release create "$TAG" "${ASSETS[@]}" \
        --repo "$RELEASE_REPO" \
        --title "DownDone $VERSION" \
        --generate-notes
else
    echo
    echo "Для публикации на GitHub выполните:"
    printf '  gh release create %q' "$TAG"
    printf ' %q' "${ASSETS[@]}"
    printf ' --repo %q --title %q --generate-notes\n' "$RELEASE_REPO" "DownDone $VERSION"
    echo
    echo "Подсказка: оставляйте предыдущие .zip в dist/release/, чтобы Sparkle автоматически создавал лёгкие .delta-патчи."
fi
