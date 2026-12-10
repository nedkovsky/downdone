#!/bin/bash
# build-dist.sh — воспроизводимая сборка DownDone.app для распространения.
#
# Этапы:
#   1. Проверка наличия исходных бинарников в Vendor/Binaries.
#   2. Проверка SHA-256 по Vendor/bundled-components.json.
#   3. Проверка архитектуры (arm64 / универсальные бинарники).
#   4. Сборка через xcodebuild (Release по умолчанию).
#   5. Копирование rclone и aria2c в bundle (Contents/Helpers) и
#      вспомогательных dylib в Contents/Frameworks, права 0755.
#   6. Проверка структуры bundle и хешей внутри .app.
#   7. Подпись: ad-hoc по умолчанию; при наличии Developer ID —
#      подготовленный полный контур (см. секцию SIGNING ниже).
#
# Использование:
#   scripts/build-dist.sh                       # Release, лёгкая сборка (без встроенных CLI-хелперов), ad-hoc подпись
#   scripts/build-dist.sh --bundled-components  # Release с полным набором встроенных компонентов из Vendor/Binaries
#   scripts/build-dist.sh --no-bundled-components
#   scripts/build-dist.sh --version 1.2.3       # build 10203 вычисляется автоматически
#   scripts/build-dist.sh --version 1.2.3 --build 42  # явный локальный override
#   MARKETING_VERSION=1.2.3 CURRENT_PROJECT_VERSION=42 scripts/build-dist.sh
#   CONFIGURATION=Debug scripts/build-dist.sh
#   CODESIGN_IDENTITY="Developer ID Application: ..." scripts/build-dist.sh
#   NOTARIZE_PROFILE=notarytool-profile KEYCHAIN_PROFILE=... (см. SIGNING)
#
# По умолчанию собирается лёгкий бандл (BUNDLE_COMPONENTS=none): встраиваются
# только OpenSSL.framework (для libdatachannel) и Contents/Resources/LICENSES/,
# а CLI-компоненты (rclone, yt-dlp, ffmpeg, ffprobe, qjs) скачиваются по
# требованию из приложения. С флагом --bundled-components (BUNDLE_COMPONENTS=full)
# встраиваются бинарники из Vendor/Binaries (см. Vendor/bundled-components.json).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CONFIGURATION="${CONFIGURATION:-Release}"
BUNDLE_COMPONENTS="${BUNDLE_COMPONENTS:-full}"
DERIVED_DATA="$REPO_ROOT/build"
DIST_DIR="$REPO_ROOT/dist"
APP_NAME="DownDone.app"
MANIFEST="Vendor/bundled-components.json"
VENDOR_BIN="Vendor/Binaries"
VENDOR_DYLIBS="$VENDOR_BIN/dylibs"
VENDOR_MODULES="Vendor/Modules"
VENDOR_WEBRTC="Vendor/WebRTC"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

VERSION_OVERRIDE="${MARKETING_VERSION:-}"
BUILD_OVERRIDE="${CURRENT_PROJECT_VERSION:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version|--build)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 требует значение"
            if [[ "$1" == --version ]]; then VERSION_OVERRIDE="$2"; else BUILD_OVERRIDE="$2"; fi
            shift 2 ;;
        --bundled-components) BUNDLE_COMPONENTS=full; shift ;;
        --no-bundled-components) BUNDLE_COMPONENTS=none; shift ;;
        *) die "Неизвестный аргумент: $1" ;;
    esac
done
[[ "$BUNDLE_COMPONENTS" == full || "$BUNDLE_COMPONENTS" == none ]] || die "BUNDLE_COMPONENTS must be full or none"
command -v python3 >/dev/null || die "python3 не найден (поставляется с Xcode Command Line Tools)"
VERSION_ARGS=()
[[ -z "$VERSION_OVERRIDE" ]] || VERSION_ARGS+=(--version "$VERSION_OVERRIDE")
[[ -z "$BUILD_OVERRIDE" ]] || VERSION_ARGS+=(--build "$BUILD_OVERRIDE")
VERSION_INFO="$(python3 scripts/release_version.py ${VERSION_ARGS[@]+"${VERSION_ARGS[@]}"})"
read -r VERSION_OVERRIDE BUILD_OVERRIDE <<< "$VERSION_INFO"
BUILD_VERSION_ARGS=("MARKETING_VERSION=$VERSION_OVERRIDE" "CURRENT_PROJECT_VERSION=$BUILD_OVERRIDE")
command -v xcodebuild >/dev/null || die "xcodebuild не найден"
command -v codesign >/dev/null || die "codesign не найден"
command -v lipo >/dev/null || die "lipo не найден"

hash_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# --- 1–3. Проверка поставки -------------------------------------------------

say "1/7. Проверка исходных бинарников"

manifest_value() {
    python3 - "$MANIFEST" "$1" "${2:-}" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
cursor = data
path = sys.argv[2]
if path:
    for key in path.split('.'):
        if not isinstance(cursor, dict) or key not in cursor:
            raise SystemExit(f"Ключ {key} не найден в манифесте")
        cursor = cursor[key]
leaf = sys.argv[3]
if leaf:
    print(cursor[leaf])
else:
    print(cursor)
PY
}

RCLONE_SHA256=$(manifest_value components.rclone binarySHA256)
ARIA2_SHA256=$(manifest_value components.aria2 binarySHA256)
YTDLP_SHA256=$(manifest_value components.yt-dlp binarySHA256)
FFMPEG_SHA256=$(manifest_value components.ffmpeg binarySHA256)
FFPROBE_SHA256=$(manifest_value components.ffprobe binarySHA256)
QUICKJS_SHA256=$(manifest_value components.quickjs binarySHA256)
LEGACY_SHA256=$(manifest_value components.openssl-legacy binarySHA256)
LIBDC_SHA256=$(manifest_value components.libdatachannel binarySHA256)
OPENSSL_PAYLOAD_SHA256=$(manifest_value components.openssl machoPayloadSHA256)
RCLONE_VERSION=$(manifest_value components.rclone version)
ARIA2_VERSION=$(manifest_value components.aria2 version)
YTDLP_VERSION=$(manifest_value components.yt-dlp version)
FFMPEG_VERSION=$(manifest_value components.ffmpeg version)
QUICKJS_VERSION=$(manifest_value components.quickjs version)
LIBDC_VERSION=$(manifest_value components.libdatachannel version)
OPENSSL_VERSION=$(manifest_value components.openssl version)

if [[ "$BUNDLE_COMPONENTS" == full ]]; then
[[ -x "$VENDOR_BIN/rclone" ]] || die "$VENDOR_BIN/rclone отсутствует или не исполняется"
[[ -x "$VENDOR_BIN/aria2c" ]] || die "$VENDOR_BIN/aria2c отсутствует или не исполняется"
[[ -x "$VENDOR_BIN/yt-dlp" ]] || die "$VENDOR_BIN/yt-dlp отсутствует или не исполняется"
[[ -x "$VENDOR_BIN/ffmpeg" ]] || die "$VENDOR_BIN/ffmpeg отсутствует или не исполняется"
[[ -x "$VENDOR_BIN/ffprobe" ]] || die "$VENDOR_BIN/ffprobe отсутствует или не исполняется"
[[ -x "$VENDOR_BIN/qjs" ]] || die "$VENDOR_BIN/qjs отсутствует или не исполняется"
fi
[[ -f "$VENDOR_WEBRTC/libdatachannel.a" ]] || die "$VENDOR_WEBRTC/libdatachannel.a отсутствует"
[[ -f "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL" ]] || die "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL отсутствует"

if [[ "$BUNDLE_COMPONENTS" == full ]]; then
actual_rclone=$(hash_of "$VENDOR_BIN/rclone")
actual_aria2=$(hash_of "$VENDOR_BIN/aria2c")
actual_ytdlp=$(hash_of "$VENDOR_BIN/yt-dlp")
actual_ffmpeg=$(hash_of "$VENDOR_BIN/ffmpeg")
actual_ffprobe=$(hash_of "$VENDOR_BIN/ffprobe")
actual_qjs=$(hash_of "$VENDOR_BIN/qjs")
fi
actual_libdc=$(hash_of "$VENDOR_WEBRTC/libdatachannel.a")
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
[[ "$actual_rclone" == "$RCLONE_SHA256" ]] || die "SHA-256 rclone не совпал с манифестом (ожидался $RCLONE_SHA256, получен $actual_rclone)"
[[ "$actual_aria2" == "$ARIA2_SHA256" ]] || die "SHA-256 aria2c не совпал с манифестом (ожидался $ARIA2_SHA256, получен $actual_aria2)"
[[ "$actual_ytdlp" == "$YTDLP_SHA256" ]] || die "SHA-256 yt-dlp не совпал с манифестом"
[[ "$actual_ffmpeg" == "$FFMPEG_SHA256" ]] || die "SHA-256 ffmpeg не совпал с манифестом"
[[ "$actual_ffprobe" == "$FFPROBE_SHA256" ]] || die "SHA-256 ffprobe не совпал с манифестом"
[[ "$actual_qjs" == "$QUICKJS_SHA256" ]] || die "SHA-256 qjs не совпал с манифестом"
fi
[[ "$actual_libdc" == "$LIBDC_SHA256" ]] || die "SHA-256 libdatachannel.a не совпал с манифестом (ожидался $LIBDC_SHA256, получен $actual_libdc)"
python3 "$REPO_ROOT/scripts/fetch-macos-webrtc.py" --verify-only || die "Проверка WebRTC/OpenSSL.framework не пройдена"
actual_openssl="$OPENSSL_PAYLOAD_SHA256"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
echo "  rclone  $RCLONE_VERSION  SHA-256 OK ($actual_rclone)"
echo "  aria2c  $ARIA2_VERSION  SHA-256 OK ($actual_aria2)"
echo "  yt-dlp  $YTDLP_VERSION  SHA-256 OK ($actual_ytdlp)"
echo "  ffmpeg  $FFMPEG_VERSION  SHA-256 OK ($actual_ffmpeg)"
echo "  ffprobe $FFMPEG_VERSION  SHA-256 OK ($actual_ffprobe)"
echo "  qjs     $QUICKJS_VERSION  SHA-256 OK ($actual_qjs)"
fi
echo "  libdatachannel $LIBDC_VERSION  SHA-256 OK ($actual_libdc)"
echo "  OpenSSL $OPENSSL_VERSION  SHA-256 OK ($actual_openssl)"

if [[ "$BUNDLE_COMPONENTS" == full ]]; then
for dylib in libssl.4.dylib libcrypto.4.dylib libssh2.1.dylib libcares.2.dylib libsqlite3.dylib libintl.8.dylib; do
    [[ -f "$VENDOR_DYLIBS/$dylib" ]] || die "$VENDOR_DYLIBS/$dylib отсутствует"
    pinned=$(manifest_value components.aria2.dependencies.bundled "$dylib")
    actual=$(hash_of "$VENDOR_DYLIBS/$dylib")
    [[ "$actual" == "$pinned" ]] || die "SHA-256 $dylib не совпал с манифестом"
done
echo "  6 dylib для aria2c: SHA-256 OK"
[[ -f "$VENDOR_MODULES/legacy.dylib" ]] || die "$VENDOR_MODULES/legacy.dylib отсутствует"
actual_legacy=$(hash_of "$VENDOR_MODULES/legacy.dylib")
[[ "$actual_legacy" == "$LEGACY_SHA256" ]] || die "SHA-256 legacy.dylib не совпал с манифестом"
echo "  OpenSSL legacy provider: SHA-256 OK"

fi
say "3/7. Архитектура"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
rclone_arch=$(lipo -info "$VENDOR_BIN/rclone" 2>/dev/null)
aria2_arch=$(lipo -info "$VENDOR_BIN/aria2c" 2>/dev/null)
ytdlp_arch=$(lipo -info "$VENDOR_BIN/yt-dlp" 2>/dev/null)
ffmpeg_arch=$(lipo -info "$VENDOR_BIN/ffmpeg" 2>/dev/null)
ffprobe_arch=$(lipo -info "$VENDOR_BIN/ffprobe" 2>/dev/null)
qjs_arch=$(lipo -info "$VENDOR_BIN/qjs" 2>/dev/null)
legacy_arch=$(lipo -info "$VENDOR_MODULES/legacy.dylib" 2>/dev/null)
fi
libdc_arch=$(lipo -info "$VENDOR_WEBRTC/libdatachannel.a" 2>/dev/null)
openssl_arch=$(lipo -info "$VENDOR_WEBRTC/OpenSSL.framework/Versions/A/OpenSSL" 2>/dev/null)
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
echo "  $rclone_arch"
echo "  $aria2_arch"
echo "  $ytdlp_arch"
echo "  $ffmpeg_arch"
echo "  $ffprobe_arch"
echo "  $qjs_arch"
echo "  $legacy_arch"
fi
echo "  $libdc_arch"
echo "  $openssl_arch"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
[[ "$rclone_arch" == *arm64* ]] || die "rclone не содержит arm64 — обновите поставку Vendor/"
[[ "$aria2_arch" == *arm64* ]] || die "aria2c не содержит arm64 — обновите поставку Vendor/"
[[ "$ytdlp_arch" == *arm64* ]] || die "yt-dlp не содержит arm64 — обновите поставку Vendor/"
[[ "$ffmpeg_arch" == *arm64* ]] || die "ffmpeg не содержит arm64 — обновите поставку Vendor/"
[[ "$ffprobe_arch" == *arm64* ]] || die "ffprobe не содержит arm64 — обновите поставку Vendor/"
[[ "$qjs_arch" == *arm64* ]] || die "qjs не содержит arm64 — обновите поставку Vendor/"
[[ "$legacy_arch" == *arm64* ]] || die "openssl legacy provider не содержит arm64"
fi
[[ "$libdc_arch" == *arm64* ]] || die "libdatachannel.a не содержит arm64 — обновите поставку Vendor/WebRTC/"
[[ "$openssl_arch" == *arm64* ]] || die "OpenSSL.framework не содержит arm64 — обновите поставку Vendor/WebRTC/"

# --- 4. Сборка ---------------------------------------------------------------

say "4/7. Сборка ($CONFIGURATION)"
# Проект по умолчанию требует Apple Development (стабильный Keychain ACL).
# На машине без сертификата собираем без подписи и подписываем ad-hoc ниже.
BUILD_SIGN_ARGS=(CODE_SIGNING_ALLOWED=YES)
if [[ "${RELEASE_SIGN:-}" == adhoc ]]; then
    BUILD_SIGN_ARGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
elif ! security find-identity -v -p codesigning 2>/dev/null \
    | grep -Eq '"(Apple Development|Developer ID Application)[^"]*"'; then
    BUILD_SIGN_ARGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
fi
xcodebuild \
    -project DownDone.xcodeproj \
    -scheme DownDone \
    -configuration "$CONFIGURATION" \
    -derivedDataPath "$DERIVED_DATA" \
    -destination 'generic/platform=macOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    "${BUILD_SIGN_ARGS[@]}" \
    ${BUILD_VERSION_ARGS[@]+"${BUILD_VERSION_ARGS[@]}"} \
    build | tail -5

APP="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME"
[[ -d "$APP" ]] || die "Продукт не найден: $APP"

# --- 5. Компоненты в bundle ---------------------------------------------------

say "5/7. Встраивание компонентов"
mkdir -p "$APP/Contents/Frameworks"
if [[ "$BUNDLE_COMPONENTS" == none ]]; then
    rm -rf "$APP/Contents/Helpers"
    rm -f "$APP/Contents/Frameworks/"{libssl.4,libcrypto.4,libssh2.1,libcares.2,libsqlite3,libintl.8}.dylib
fi
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
mkdir -p "$APP/Contents/Helpers"
install -m 0755 "$VENDOR_BIN/rclone"  "$APP/Contents/Helpers/rclone"
install -m 0755 "$VENDOR_BIN/aria2c" "$APP/Contents/Helpers/aria2c"
install -m 0755 "$VENDOR_BIN/yt-dlp" "$APP/Contents/Helpers/yt-dlp"
install -m 0755 "$VENDOR_BIN/ffmpeg" "$APP/Contents/Helpers/ffmpeg"
install -m 0755 "$VENDOR_BIN/ffprobe" "$APP/Contents/Helpers/ffprobe"
install -m 0755 "$VENDOR_BIN/qjs" "$APP/Contents/Helpers/qjs"
for dylib in libssl.4.dylib libcrypto.4.dylib libssh2.1.dylib libcares.2.dylib libsqlite3.dylib libintl.8.dylib; do
    install -m 0755 "$VENDOR_DYLIBS/$dylib" "$APP/Contents/Frameworks/$dylib"
done
mkdir -p "$APP/Contents/Frameworks/ossl-modules"
install -m 0644 "$VENDOR_MODULES/legacy.dylib" "$APP/Contents/Frameworks/ossl-modules/legacy.dylib"
fi
if [[ ! -d "$APP/Contents/Frameworks/OpenSSL.framework" ]]; then
    cp -R "$VENDOR_WEBRTC/OpenSSL.framework" "$APP/Contents/Frameworks/OpenSSL.framework"
fi
rm -rf "$APP/Contents/Resources/LICENSES"
mkdir -p "$APP/Contents/Resources"
cp -R "$REPO_ROOT/Vendor/LICENSES" "$APP/Contents/Resources/LICENSES"
for project_notice in LICENSE-MIT LICENSE-APACHE NOTICE BRANDING.md TRADEMARKS.md; do
    cp "$REPO_ROOT/$project_notice" "$APP/Contents/Resources/LICENSES/$project_notice"
done
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
echo "  $APP/Contents/Helpers/rclone"
echo "  $APP/Contents/Helpers/aria2c"
echo "  $APP/Contents/Helpers/yt-dlp"
echo "  $APP/Contents/Helpers/ffmpeg"
echo "  $APP/Contents/Helpers/ffprobe"
echo "  $APP/Contents/Helpers/qjs"
echo "  $APP/Contents/Frameworks/*.dylib (6)"
fi
echo "  $APP/Contents/Frameworks/OpenSSL.framework"
echo "  $APP/Contents/Resources/LICENSES/"

# --- 6. Проверка структуры и целостности --------------------------------------

say "6/7. Проверка bundle"
[[ -x "$APP/Contents/MacOS/DownDone" ]] || die "Главный исполняемый файл DownDone не найден"
[[ -f "$APP/Contents/Frameworks/OpenSSL.framework/Versions/A/OpenSSL" ]] || die "Встроенный OpenSSL.framework отсутствует в bundle"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
[[ -f "$APP/Contents/Frameworks/ossl-modules/legacy.dylib" ]] || die "OpenSSL legacy provider отсутствует в bundle"
fi
[[ -f "$APP/Contents/Resources/AppIcon.icns" ]] || die "Иконка приложения AppIcon.icns отсутствует в bundle"
for license_file in \
    LICENSE-MIT \
    LICENSE-APACHE \
    NOTICE \
    BRANDING.md \
    TRADEMARKS.md \
    THIRD-PARTY-NOTICES.txt \
    aria2-COPYING.GPL \
    ffmpeg-COPYING.GPLv3 \
    rclone-BSD-3-COPYING \
    libdatachannel-MPL-2.0.txt \
    OpenSSL-Apache-2.0.txt \
    yt-dlp-UNLICENSE.txt \
    quickjs-ng-MIT.txt
do
    [[ -f "$APP/Contents/Resources/LICENSES/$license_file" ]] || die "Лицензия $license_file отсутствует в $APP/Contents/Resources/LICENSES"
done
echo "  Resources: AppIcon.icns и LICENSES/ OK"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
bundled_rclone=$(hash_of "$APP/Contents/Helpers/rclone")
bundled_aria2=$(hash_of "$APP/Contents/Helpers/aria2c")
bundled_ytdlp=$(hash_of "$APP/Contents/Helpers/yt-dlp")
bundled_ffmpeg=$(hash_of "$APP/Contents/Helpers/ffmpeg")
bundled_ffprobe=$(hash_of "$APP/Contents/Helpers/ffprobe")
bundled_qjs=$(hash_of "$APP/Contents/Helpers/qjs")
[[ "$bundled_rclone" == "$RCLONE_SHA256" ]] || die "SHA-256 встроенного rclone отличается от манифеста: $bundled_rclone"
[[ "$bundled_aria2" == "$ARIA2_SHA256" ]] || die "SHA-256 встроенного aria2c отличается от манифеста: $bundled_aria2"
[[ "$bundled_ytdlp" == "$YTDLP_SHA256" ]] || die "SHA-256 встроенного yt-dlp отличается от манифеста"
[[ "$bundled_ffmpeg" == "$FFMPEG_SHA256" ]] || die "SHA-256 встроенного ffmpeg отличается от манифеста"
[[ "$bundled_ffprobe" == "$FFPROBE_SHA256" ]] || die "SHA-256 встроенного ffprobe отличается от манифеста"
[[ "$bundled_qjs" == "$QUICKJS_SHA256" ]] || die "SHA-256 встроенного qjs отличается от манифеста"
echo "  Helpers: хеши совпали с манифестом"

rclone_version=$("$APP/Contents/Helpers/rclone" --version | head -1)
aria2_version=$(OPENSSL_MODULES="$APP/Contents/Frameworks/ossl-modules" "$APP/Contents/Helpers/aria2c" --version | head -1)
ytdlp_version=$("$APP/Contents/Helpers/yt-dlp" --version | head -1)
ffmpeg_version=$("$APP/Contents/Helpers/ffmpeg" -version 2>/dev/null | head -1)
ffprobe_version=$("$APP/Contents/Helpers/ffprobe" -version 2>/dev/null | head -1)
qjs_version=$("$APP/Contents/Helpers/qjs" --help 2>&1 | head -1)
echo "  $rclone_version"
echo "  $aria2_version"
echo "  yt-dlp $ytdlp_version"
echo "  $ffmpeg_version"
echo "  $ffprobe_version"
echo "  $qjs_version"
[[ "$rclone_version" == *"v$RCLONE_VERSION"* ]] || die "Встроенный rclone сообщил неожиданную версию"
[[ "$aria2_version" == *"version $ARIA2_VERSION"* ]] || die "Встроенный aria2c сообщил неожиданную версию"
[[ "$ytdlp_version" == "$YTDLP_VERSION" ]] || die "Встроенный yt-dlp сообщил неожиданную версию"
[[ "$ffmpeg_version" == *"ffmpeg version"* ]] || die "Встроенный ffmpeg не запустился"
[[ "$ffprobe_version" == *"ffprobe version"* ]] || die "Встроенный ffprobe не запустился"
[[ "$qjs_version" == *"QuickJS"* ]] || die "Встроенный qjs не запустился"

# Запуск без Homebrew в PATH: доказательство автономности компонентов.
scrubbed_rclone=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$APP/Contents/Helpers/rclone" --version | head -1)
scrubbed_aria2=$(env -i HOME="$HOME" PATH=/usr/bin:/bin DYLD_LIBRARY_PATH= OPENSSL_MODULES="$APP/Contents/Frameworks/ossl-modules" "$APP/Contents/Helpers/aria2c" --version | head -1)
scrubbed_ytdlp=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$APP/Contents/Helpers/yt-dlp" --version | head -1)
scrubbed_ffmpeg=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$APP/Contents/Helpers/ffmpeg" -version 2>/dev/null | head -1)
scrubbed_ffprobe=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$APP/Contents/Helpers/ffprobe" -version 2>/dev/null | head -1)
scrubbed_qjs=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$APP/Contents/Helpers/qjs" --help 2>&1 | head -1)
[[ "$scrubbed_rclone" == *"v$RCLONE_VERSION"* ]] || die "rclone из bundle не запустился без Homebrew в PATH"
[[ "$scrubbed_aria2" == *"version $ARIA2_VERSION"* ]] || die "aria2c из bundle не запустился без Homebrew в PATH (проверьте релокацию dylib)"
[[ "$scrubbed_ytdlp" == "$YTDLP_VERSION" ]] || die "yt-dlp из bundle не запустился без Homebrew/Python в PATH"
[[ "$scrubbed_ffmpeg" == *"ffmpeg version"* ]] || die "ffmpeg из bundle не запустился без Homebrew в PATH"
[[ "$scrubbed_ffprobe" == *"ffprobe version"* ]] || die "ffprobe из bundle не запустился без Homebrew в PATH"
[[ "$scrubbed_qjs" == *"QuickJS"* ]] || die "qjs из bundle не запустился без Homebrew в PATH"
echo "  Запуск без Homebrew/Python в PATH: OK"

# Dylib-зависимости aria2c не должны ссылаться на /opt/homebrew.
if otool -L "$APP/Contents/Helpers/aria2c" | grep -q "/opt/homebrew"; then
    die "aria2c всё ещё ссылается на /opt/homebrew — релокация не применилась"
fi
echo "  aria2c: внешних ссылок на /opt/homebrew нет"
else
    if [[ -d "$APP/Contents/Helpers" ]] && [[ -n "$(ls -A "$APP/Contents/Helpers")" ]]; then
        die "Лёгкая сборка не должна содержать бинарники в $APP/Contents/Helpers"
    fi
    echo "  Helpers: не встроены (лёгкая сборка; скачиваются по требованию)"
fi

# --- 7. Подпись ----------------------------------------------------------------

say "7/7. Подпись"

# Встроенные helpers и dylib уже содержат валидную ad-hoc подпись из поставки
# Vendor/, поэтому повторное подписание НЕ выполняется и хеши из манифеста
# остаются достоверными. Проверяем, что вложенный код валиден.
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
codesign --verify "$APP/Contents/Helpers/rclone" || die "Встроенный rclone не имеет валидной подписи"
codesign --verify "$APP/Contents/Helpers/aria2c" || die "Встроенный aria2c не имеет валидной подписи"
codesign --verify "$APP/Contents/Helpers/yt-dlp" || die "Встроенный yt-dlp не имеет валидной подписи"
codesign --verify "$APP/Contents/Helpers/ffmpeg" || die "Встроенный ffmpeg не имеет валидной подписи"
codesign --verify "$APP/Contents/Helpers/ffprobe" || die "Встроенный ffprobe не имеет валидной подписи"
codesign --verify "$APP/Contents/Helpers/qjs" || die "Встроенный qjs не имеет валидной подписи"
for dylib in libssl.4.dylib libcrypto.4.dylib libssh2.1.dylib libcares.2.dylib libsqlite3.dylib libintl.8.dylib; do
    codesign --verify "$APP/Contents/Frameworks/$dylib" >/dev/null 2>&1 \
        || codesign -f -s - "$APP/Contents/Frameworks/$dylib"
done
fi
codesign --verify "$APP/Contents/Frameworks/OpenSSL.framework" >/dev/null 2>&1 \
    || codesign -f -s - "$APP/Contents/Frameworks/OpenSSL.framework"
if [[ -f "$APP/Contents/Frameworks/ossl-modules/legacy.dylib" ]]; then
    codesign --verify "$APP/Contents/Frameworks/ossl-modules/legacy.dylib" >/dev/null 2>&1 \
        || codesign -f -s - "$APP/Contents/Frameworks/ossl-modules/legacy.dylib"
fi

# SIGNING: контур для будущей полноценной подписи и notarization.
#   1) codesign --force --options runtime --timestamp --sign "$IDENT" каждый
#      dylib/helper, затем приложение: это изменит байты вложенных бинарников,
#      поэтому вместе с релизом обновляются SHA-256 в Vendor/bundled-components.json
#      и в DownDone/Services/DependencyCatalog.swift.
#   2) xcrun notarytool submit dist/*.dmg --keychain-profile "$NOTARIZE_PROFILE" --wait
#   3) xcrun staple staple dist/DownDone.app
# Ни Gatekeeper, ни Hardened Runtime не отключаются; quarantine-атрибуты
# пользовательских файлов не затрагиваются.

SHARE_EXTENSION="$APP/Contents/PlugIns/DownDoneShare.appex"
SHARE_ENTITLEMENTS="$REPO_ROOT/ShareExtension/ShareExtension.entitlements"
[[ -d "$SHARE_EXTENSION" ]] || die "Не найдено расширение DownDoneShare.appex"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    echo "  Подпись Developer ID: $CODESIGN_IDENTITY"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    for helper in rclone aria2c yt-dlp ffmpeg ffprobe qjs; do
        codesign --force --options runtime --timestamp \
            --sign "$CODESIGN_IDENTITY" "$APP/Contents/Helpers/$helper"
    done
    for dylib in libssl.4.dylib libcrypto.4.dylib libssh2.1.dylib libcares.2.dylib libsqlite3.dylib libintl.8.dylib; do
        codesign --force --options runtime --timestamp \
            --sign "$CODESIGN_IDENTITY" "$APP/Contents/Frameworks/$dylib"
    done
fi
    codesign --force --options runtime --timestamp \
        --sign "$CODESIGN_IDENTITY" "$APP/Contents/Frameworks/OpenSSL.framework"
    if [[ -f "$APP/Contents/Frameworks/ossl-modules/legacy.dylib" ]]; then
        codesign --force --options runtime --timestamp \
            --sign "$CODESIGN_IDENTITY" "$APP/Contents/Frameworks/ossl-modules/legacy.dylib"
    fi
    if [[ -d "$APP/Contents/Frameworks/Sparkle.framework" ]]; then
        codesign --force --deep --options runtime --timestamp \
            --sign "$CODESIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"
    fi
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" \
        --entitlements "$SHARE_ENTITLEMENTS" "$SHARE_EXTENSION"
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP"
    echo "  ВНИМАНИЕ: после подписи Developer ID обновите SHA-256 в bundled-components.json"
    echo "  и DependencyCatalog.swift (см. SIGNING в этом скрипте)."
elif [[ "${RELEASE_SIGN:-}" == "adhoc" ]]; then
    if [[ -d "$APP/Contents/Frameworks/Sparkle.framework" ]]; then
        codesign --force --deep --sign - "$APP/Contents/Frameworks/Sparkle.framework"
    fi
    codesign --force --sign - --entitlements "$SHARE_ENTITLEMENTS" "$SHARE_EXTENSION"
    codesign --force --sign - "$APP"
    echo "  Ad-hoc подпись (для публичных open-source релизов GitHub)"
else
    # Этап 8.1: стабильная локальная подпись для цикла разработки.
    # Ad-hoc подпись меняет designated requirement при каждой пересборке
    # (cdhash), из-за чего macOS заново спрашивает доступ к Keychain.
    # Если в связке ключей есть Apple Development / Developer ID сертификат,
    # подписываем приложение им: designated requirement закрепляется за
    # сертификатом и пересборки сохраняют доверие Keychain.
    # Вложенные helpers при этом остаются с валидной ad-hoc подписью
    # (их SHA-256 не меняются — DependencyCatalog продолжает работать).
    LOCAL_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -Eo '"(Apple Development|Developer ID Application)[^"]*"' \
        | head -1 | tr -d '"')"
    if [[ -n "$LOCAL_IDENTITY" ]]; then
        codesign --force --sign "$LOCAL_IDENTITY" --entitlements "$SHARE_ENTITLEMENTS" "$SHARE_EXTENSION"
        codesign --force --sign "$LOCAL_IDENTITY" "$APP"
        echo "  Подпись локальным сертификатом: $LOCAL_IDENTITY (стабильный Keychain ACL)"
    else
        codesign --force --sign - --entitlements "$SHARE_ENTITLEMENTS" "$SHARE_EXTENSION"
        codesign --force --sign - "$APP" 2>/dev/null || true
        echo "  Ad-hoc подпись (сертификат не найден; Keychain может переспрашивать после пересборок)"
    fi
fi

codesign --verify --strict "$APP" || die "Итоговая подпись .app не прошла проверку"
echo "  codesign --verify --strict: OK"
SIGNATURE_INFO=$(codesign -dv "$APP" 2>&1 | grep -m1 "Signature=" || true)
echo "  $SIGNATURE_INFO  (ad-hoc = тестовая подпись, notarization не выполнялась)"

# --- Результат ------------------------------------------------------------------

mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/$APP_NAME"
cp -R "$APP" "$DIST_DIR/$APP_NAME"
echo "----------------------------------------------------------------"
echo "Готово: $DIST_DIR/$APP_NAME"
if [[ "$BUNDLE_COMPONENTS" == full ]]; then
    echo "Компоненты: rclone $RCLONE_VERSION, aria2 $ARIA2_VERSION, yt-dlp $YTDLP_VERSION,"
    echo "            FFmpeg/FFprobe $FFMPEG_VERSION, QuickJS $QUICKJS_VERSION (arm64/universal)"
else
    echo "Компоненты: лёгкая сборка (CLI-компоненты скачиваются по требованию; OpenSSL.framework встроен)"
fi
echo "Далее: scripts/create-dmg.sh"
