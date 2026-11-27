#!/bin/bash
# performance-9a1.sh — реальные замеры анализа ссылки и медиаскачивания.
# Использует production-сервисы DownDone и временные каталоги; сеть нужна.
# Не входит в run-verify: внешняя платформа не должна выглядеть регрессией.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p build/verify

source scripts/verify-core-sources.sh
SOURCES=("${MODELS[@]}" "${SERVICES_CORE[@]}")

echo "== Компиляция performance-9a1"
if ! swiftc -swift-version 6 -O -o build/verify/performance-9a1 \
    Tools/Performance9A1.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция performance-9a1"
    exit 1
fi

echo "== Реальные замеры (YouTube; вторая платформа — по доступности)"
./build/verify/performance-9a1
