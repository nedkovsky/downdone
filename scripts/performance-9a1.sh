#!/bin/bash
# performance-9a1.sh — реальные замеры анализа ссылки и медиаскачивания.
# Использует production-сервисы DownDone и временные каталоги; сеть нужна.
# Не входит в run-verify: внешняя платформа не должна выглядеть регрессией.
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

echo "== Компиляция performance-9a1"
if ! swiftc -swift-version 6 -O -o "$verify_dir/performance-9a1" \
    Tools/Performance9A1.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция performance-9a1"
    exit 1
fi

echo "== Реальные замеры (YouTube; вторая платформа — по доступности)"
"$verify_dir/performance-9a1"
