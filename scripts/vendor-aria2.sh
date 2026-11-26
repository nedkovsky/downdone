#!/bin/bash
# vendor-aria2.sh — повторная поставка aria2c для встраивания в DownDone.
#
# Официальные релизы aria2 НЕ содержат macOS-бинарники (только Windows,
# Android и исходный код). Для macOS проект aria2 рекомендует сборку из
# исходников; Homebrew собирает aria2c из официального tarball release-1.37.0
# (см. Vendor/bundled-components.json → components.aria2.source).
#
# Homebrew-бинарник зависит от dylib внутри /opt/homebrew, поэтому для
# автономной работы внутри .app выполняется релокация:
#   1. Копирование бинарника и 6 dylib в Vendor/Binaries.
#   2. install_name_tool: все /opt/homebrew/... ссылки → @rpath/...
#   3. LC_RPATH: aria2c → @loader_path/../Frameworks,
#      libssh2/libssl → @loader_path (внутри Contents/Frameworks).
#   4. Обновление ad-hoc подписей изменённых файлов.
#   5. Хеши итоговых файлов фиксируются в bundled-components.json
#      и DownDone/Services/DependencyCatalog.swift.
#
# Скрипт требует подтверждения: он перезапишет текущую поставку Vendor/.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

VENDOR_BIN="Vendor/Binaries"
VENDOR_DYLIBS="$VENDOR_BIN/dylibs"

echo "Этот скрипт перезапишет $VENDOR_BIN из Homebrew."
read -r -p "Продолжить? [y/N] " answer
[[ "$answer" == "y" ]] || exit 0

[[ -x /opt/homebrew/bin/aria2c ]] || { echo "aria2c Homebrew не найден"; exit 1; }
aria2_version=$(/opt/homebrew/bin/aria2c --version | head -1)
echo "Поставляем: $aria2_version"

mkdir -p "$VENDOR_DYLIBS"

install -m 0755 "$(readlink -f /opt/homebrew/bin/aria2c)" "$VENDOR_BIN/aria2c"

install -m 0755 /opt/homebrew/opt/openssl@4/lib/libssl.4.dylib     "$VENDOR_DYLIBS/libssl.4.dylib"
install -m 0755 /opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib  "$VENDOR_DYLIBS/libcrypto.4.dylib"
install -m 0755 /opt/homebrew/opt/libssh2/lib/libssh2.1.dylib      "$VENDOR_DYLIBS/libssh2.1.dylib"
install -m 0755 /opt/homebrew/opt/c-ares/lib/libcares.2.dylib      "$VENDOR_DYLIBS/libcares.2.dylib"
install -m 0755 /opt/homebrew/opt/sqlite/lib/libsqlite3.dylib      "$VENDOR_DYLIBS/libsqlite3.dylib"
install -m 0755 /opt/homebrew/opt/gettext/lib/libintl.8.dylib      "$VENDOR_DYLIBS/libintl.8.dylib"

install_name_tool -change /opt/homebrew/opt/sqlite/lib/libsqlite3.dylib     @rpath/libsqlite3.dylib  "$VENDOR_BIN/aria2c"
install_name_tool -change /opt/homebrew/opt/openssl@4/lib/libssl.4.dylib    @rpath/libssl.4.dylib    "$VENDOR_BIN/aria2c"
install_name_tool -change /opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib @rpath/libcrypto.4.dylib "$VENDOR_BIN/aria2c"
install_name_tool -change /opt/homebrew/opt/libssh2/lib/libssh2.1.dylib     @rpath/libssh2.1.dylib   "$VENDOR_BIN/aria2c"
install_name_tool -change /opt/homebrew/opt/c-ares/lib/libcares.2.dylib     @rpath/libcares.2.dylib  "$VENDOR_BIN/aria2c"
install_name_tool -change /opt/homebrew/opt/gettext/lib/libintl.8.dylib     @rpath/libintl.8.dylib   "$VENDOR_BIN/aria2c"
install_name_tool -add_rpath @loader_path/../Frameworks "$VENDOR_BIN/aria2c"

# Внутри dylib: ссылки на соседей тоже должны быть @rpath.
install_name_tool -change /opt/homebrew/opt/openssl@4/lib/libssl.4.dylib    @rpath/libssl.4.dylib    "$VENDOR_DYLIBS/libssh2.1.dylib"
install_name_tool -change /opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib @rpath/libcrypto.4.dylib "$VENDOR_DYLIBS/libssh2.1.dylib"
install_name_tool -add_rpath @loader_path "$VENDOR_DYLIBS/libssh2.1.dylib"
install_name_tool -change /opt/homebrew/opt/openssl@4/lib/libssl.4.dylib    @rpath/libssl.4.dylib    "$VENDOR_DYLIBS/libssl.4.dylib" 2>/dev/null || true
install_name_tool -change /opt/homebrew/Cellar/openssl@4/*/lib/libcrypto.4.dylib @rpath/libcrypto.4.dylib "$VENDOR_DYLIBS/libssl.4.dylib"
install_name_tool -add_rpath @loader_path "$VENDOR_DYLIBS/libssl.4.dylib"

codesign -f -s - "$VENDOR_BIN/aria2c" "$VENDOR_DYLIBS/libssh2.1.dylib" "$VENDOR_DYLIBS/libssl.4.dylib"

echo
echo "Готово. Обновите SHA-256 в:"
echo "  - Vendor/bundled-components.json (components.aria2.binarySHA256, dependencies.bundled.*)"
echo "  - DownDone/Services/DependencyCatalog.swift (aria2.bundledSHA256)"
echo
echo "Итоговые хеши:"
shasum -a 256 "$VENDOR_BIN/aria2c" "$VENDOR_DYLIBS"/*.dylib
