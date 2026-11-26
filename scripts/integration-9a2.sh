#!/bin/bash
# integration-9a2.sh — реальная проверка ограниченного режима метаданных:
# публичное видео Facebook без vcodec/acodec/разрешения. Не входит в run-verify.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p build/verify

SOURCES=(
    DownDone/Models/*.swift
    DownDone/Services/*.swift
    DownDone/Services/Platform/*.swift
    DownDone/Utilities/*.swift
)

echo "== Компиляция integration-9a2"
if ! swiftc -swift-version 6 -O -o build/verify/integration-9a2 \
    Tools/Integration9A2.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция integration-9a2"
    exit 1
fi

echo "== Реальная проверка (Facebook, неполные метаданные)"
./build/verify/integration-9a2
