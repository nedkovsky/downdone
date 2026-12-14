#!/bin/bash
# integration-9a.sh — реальная сетевая проверка этапа 9A.
# Скачивает короткое публичное видео YouTube (видео + MP3), проверяет
# результат FFprobe. Не входит в run-verify: недоступность внешнего
# сервиса не должна выглядеть как регрессия приложения.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
verify_dir="$(mktemp -d "${TMPDIR:-/tmp}/downdone-verify.XXXXXXXX")" || exit 1
trap 'rm -rf -- "$verify_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

source scripts/verify-core-sources.sh
SOURCES=("${MODELS[@]}" "${SERVICES_CORE[@]}")

echo "== Компиляция integration-9a"
if ! swiftc -swift-version 6 -O -o "$verify_dir/integration-9a" \
    Tools/Integration9A.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция integration-9a"
    exit 1
fi

echo "== Реальная проверка медиазагрузок"
"$verify_dir/integration-9a" "$@"
