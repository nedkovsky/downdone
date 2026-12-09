#!/bin/bash
# build-macos-intel.sh — сборка DownDone.app для Intel-процессоров (x86_64),
# macOS 15.0+. Повторяет этапы scripts/build-dist.sh, но использует
# Intel-поставку из Vendor/Binaries/x86_64 и Vendor/WebRTC/x86_64
# (см. Vendor/bundled-components-x86_64.json) и собирает только x86_64.
#
# Использование:
#   scripts/build-macos-intel.sh
#   scripts/build-macos-intel.sh --no-bundled-components
#   CONFIGURATION=Debug scripts/build-macos-intel.sh
#
# Результат: dist-intel/DownDone.app и
# dist-intel/DownDone-<version>-macos-x86_64.zip.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CONFIGURATION="${CONFIGURATION:-Release}"
BUNDLE_COMPONENTS="${BUNDLE_COMPONENTS:-full}"
DERIVED_DATA="$REPO_ROOT/build-intel"
DIST_DIR="$REPO_ROOT/dist-intel"
APP_NAME="DownDone.app"
MANIFEST="Vendor/bundled-components-x86_64.json"
VENDOR_BIN="Vendor/Binaries/x86_64"
VENDOR_WEBRTC="Vendor/WebRTC/x86_64"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundled-components) BUNDLE_COMPONENTS=full; shift ;;
        --no-bundled-components) BUNDLE_COMPONENTS=none; shift ;;
        *) die "Неизвестный аргумент: $1" ;;
    esac
done
[[ "$BUNDLE_COMPONENTS" == full || "$BUNDLE_COMPONENTS" == none ]] || die "BUNDLE_COMPONENTS must be full or none"
command -v python3 >/dev/null || die "python3 не найден"
command -v xcodebuild >/dev/null || die "xcodebuild не найден"
command -v codesign >/dev/null || die "codesign не найден"
command -v lipo >/dev/null || die "lipo не найден"

read -r VERSION_OVERRIDE BUILD_OVERRIDE <<< "$(python3 scripts/release_version.py)"
BUILD_VERSION_ARGS=("MARKETING_VERSION=$VERSION_OVERRIDE" "CURRENT_PROJECT_VERSION=$BUILD_OVERRIDE")

hash_of() { shasum -a 256 "$1" | awk '{print $1}'; }

manifest_value() {
    python3 - "$MANIFEST" "$1" "${2:-}" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
cursor = data
for key in sys.argv[2].split('.'):
    cursor = cursor[key]
print(cursor[sys.argv[3]] if len(sys.argv) > 3 and sys.argv[3] else cursor)
PY
}

# --- 1. Проверка поставки -----------------------------------------------------

say "1/6. Проверка Intel-поставки"
[[ -d "$VENDOR_BIN" ]] || die "$VENDOR_BIN отсутствует (см. Vendor/bundled-components-x86_64.json)"
[[ -f "$VENDOR_WEBRTC/libdatachannel.a" ]] || die "$VENDOR_WEBRTC/libdatachannel.a отсутствует"
[[ -f "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL" ]] || die "$VENDOR_WEBRTC/OpenSSL.framework отсутствует"

if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    for pair in rclone:rclone aria2:aria2c yt-dlp:yt-dlp ffmpeg:ffmpeg ffprobe:ffprobe quickjs:qjs; do
        component="${pair%%:*}"
        executable="$VENDOR_BIN/${pair##*:}"
        [[ -x "$executable" ]] || die "$executable отсутствует или не исполняется"
        expected=$(manifest_value "components.$component.binarySHA256")
        actual=$(hash_of "$executable")
        [[ "$actual" == "$expected" ]] || die "SHA-256 $executable не совпал с манифестом"
    done
fi
actual_libdc=$(hash_of "$VENDOR_WEBRTC/libdatachannel.a")
[[ "$actual_libdc" == "$(manifest_value components.libdatachannel.binarySHA256)" ]] || die "SHA-256 libdatachannel.a не совпал с манифестом"
actual_openssl=$(hash_of "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL")
[[ "$actual_openssl" == "$(manifest_value components.openssl.binarySHA256)" ]] || die "SHA-256 OpenSSL.framework не совпал с манифестом"
echo "  Поставка Intel: SHA-256 OK"

say "2/6. Архитектура (x86_64)"
check_arch() {
    local file="$1"
    [[ "$(lipo -archs "$file" 2>/dev/null)" == *x86_64* ]] || die "$file не содержит x86_64"
}
check_arch "$VENDOR_WEBRTC/libdatachannel.a"
check_arch "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    for binary in rclone aria2c yt-dlp ffmpeg ffprobe qjs; do
        check_arch "$VENDOR_BIN/$binary"
    done
    echo "  Helpers и WebRTC: x86_64 OK"
fi

# --- 3. Сборка ----------------------------------------------------------------

say "3/6. Сборка ($CONFIGURATION, x86_64)"
# Собираем без подписи: bundle модифицируется после сборки (Intel-хелперы и
# x86_64 OpenSSL.framework), затем всё подписывается ad-hoc в шаге 6.
BUILD_SIGN_ARGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
xcodebuild \
    -project DownDone.xcodeproj \
    -scheme DownDone \
    -configuration "$CONFIGURATION" \
    -derivedDataPath "$DERIVED_DATA" \
    -destination 'generic/platform=macOS' ARCHS=x86_64 ONLY_ACTIVE_ARCH=NO \
    'FRAMEWORK_SEARCH_PATHS=$(PROJECT_DIR)/Vendor/WebRTC/x86_64' \
    'LIBRARY_SEARCH_PATHS=$(PROJECT_DIR)/Vendor/WebRTC/x86_64' \
    'HEADER_SEARCH_PATHS=$(inherited) $(PROJECT_DIR)/Vendor/WebRTC/include' \
    'SWIFT_INCLUDE_PATHS=$(PROJECT_DIR)/Vendor/WebRTC/include' \
    "${BUILD_SIGN_ARGS[@]}" \
    "${BUILD_VERSION_ARGS[@]}" \
    build | tail -5

APP="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME"
[[ -d "$APP" ]] || die "Продукт не найден: $APP"

# --- 4. Компоненты в bundle ---------------------------------------------------

say "4/6. Встраивание компонентов Intel"
mkdir -p "$APP/Contents/Frameworks"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    mkdir -p "$APP/Contents/Helpers"
    for binary in rclone aria2c yt-dlp ffmpeg ffprobe qjs; do
        install -m 0755 "$VENDOR_BIN/$binary" "$APP/Contents/Helpers/$binary"
    done
else
    rm -rf "$APP/Contents/Helpers"
fi
# Copy Frameworks в Xcode встраивает arm64-срез; заменяем на x86_64.
rm -rf "$APP/Contents/Frameworks/OpenSSL.framework"
cp -R "$VENDOR_WEBRTC/OpenSSL.framework" "$APP/Contents/Frameworks/OpenSSL.framework"
rm -rf "$APP/Contents/Resources/LICENSES"
mkdir -p "$APP/Contents/Resources"
cp -R "$REPO_ROOT/Vendor/LICENSES" "$APP/Contents/Resources/LICENSES"
for project_notice in LICENSE-MIT LICENSE-APACHE NOTICE BRANDING.md TRADEMARKS.md; do
    cp "$REPO_ROOT/$project_notice" "$APP/Contents/Resources/LICENSES/$project_notice"
done
# Публичный appcast содержит только arm64-сборки: автообновление на Intel
# установило бы несовместимую версию. Убираем ленту обновлений из Intel-сборки.
/usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$APP/Contents/Info.plist" 2>/dev/null || true
echo "  $APP/Contents/Frameworks/OpenSSL.framework (x86_64)"

# --- 5. Проверка bundle --------------------------------------------------------

say "5/6. Проверка bundle x86_64"
check_arch "$APP/Contents/MacOS/DownDone"
check_arch "$APP/Contents/Frameworks/OpenSSL.framework/Versions/A/OpenSSL"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    for pair in rclone:rclone aria2:aria2c yt-dlp:yt-dlp ffmpeg:ffmpeg ffprobe:ffprobe quickjs:qjs; do
        check_arch "$APP/Contents/Helpers/${pair##*:}"
        expected=$(manifest_value "components.${pair%%:*}.binarySHA256")
        actual=$(hash_of "$APP/Contents/Helpers/${pair##*:}")
        [[ "$actual" == "$expected" ]] || die "SHA-256 встроенного ${pair##*:} отличается от манифеста"
    done
    # Запуск через Rosetta на Apple Silicon: доказывает, что бинарники рабочие.
    arch_prefix=()
    [[ "$(uname -m)" == "arm64" ]] && arch_prefix=(arch -x86_64)
    rclone_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/rclone" --version | head -1)
    aria2_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/aria2c" --version | head -1)
    ytdlp_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/yt-dlp" --version | head -1)
    ffmpeg_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/ffmpeg" -version 2>/dev/null | head -1)
    ffprobe_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/ffprobe" -version 2>/dev/null | head -1)
    qjs_version=$("${arch_prefix[@]}" "$APP/Contents/Helpers/qjs" --help 2>&1 | head -1)
    echo "  $rclone_version"
    echo "  $aria2_version"
    echo "  yt-dlp $ytdlp_version"
    echo "  $ffmpeg_version"
    echo "  $ffprobe_version"
    echo "  $qjs_version"
    [[ "$rclone_version" == *"v1.76.0"* ]] || die "rclone не запустился"
    [[ "$aria2_version" == *"version 1.37.0"* ]] || die "aria2c не запустился (проверьте OpenSSL.framework)"
    [[ "$ytdlp_version" == "2026.11.23" ]] || die "yt-dlp не запустился"
    [[ "$ffmpeg_version" == *"ffmpeg version"* ]] || die "ffmpeg не запустился"
    [[ "$ffprobe_version" == *"ffprobe version"* ]] || die "ffprobe не запустился"
    [[ "$qjs_version" == *"QuickJS"* ]] || die "qjs не запустился"
    if otool -L "$APP/Contents/Helpers/aria2c" | grep -qE "/opt/homebrew|/usr/local/Cellar"; then
        die "aria2c ссылается на Homebrew — Intel-поставка не автономна"
    fi
    echo "  Внешних ссылок на Homebrew нет"
fi

# --- 6. Подпись и упаковка -----------------------------------------------------

say "6/6. Ad-hoc подпись и упаковка"
codesign --force --sign - "$APP/Contents/Frameworks/OpenSSL.framework"
if [[ -d "$APP/Contents/Frameworks/Sparkle.framework" ]]; then
    codesign --force --deep --sign - "$APP/Contents/Frameworks/Sparkle.framework"
fi
SHARE_EXTENSION="$APP/Contents/PlugIns/DownDoneShare.appex"
SHARE_ENTITLEMENTS="$REPO_ROOT/ShareExtension/ShareExtension.entitlements"
if [[ -d "$SHARE_EXTENSION" ]]; then
    codesign --force --sign - --entitlements "$SHARE_ENTITLEMENTS" "$SHARE_EXTENSION"
fi
# Helpers НЕ переподписываются: codesign меняет байты, а хеши в
# Vendor/bundled-components-x86_64.json и DependencyCatalog должны совпадать
# с файлами внутри bundle. Для Intel-сборок ad-hoc подпись хелперов не
# требуется (в отличие от arm64).
codesign --force --sign - "$APP"
codesign --verify --strict "$APP" || die "Ad-hoc подпись приложения не прошла проверку"

mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/$APP_NAME"
ditto "$APP" "$DIST_DIR/$APP_NAME"
ZIP="$DIST_DIR/DownDone-${VERSION_OVERRIDE}-macos-x86_64.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$DIST_DIR/$APP_NAME" "$ZIP"
echo "  $DIST_DIR/$APP_NAME"
echo "  $ZIP"
