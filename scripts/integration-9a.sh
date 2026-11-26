#!/bin/bash
# integration-9a.sh — реальная сетевая проверка этапа 9A.
# Скачивает короткое публичное видео YouTube (видео + MP3), проверяет
# результат FFprobe. Не входит в run-verify: недоступность внешнего
# сервиса не должна выглядеть как регрессия приложения.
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

echo "== Компиляция integration-9a"
if ! swiftc -swift-version 6 -O -o build/verify/integration-9a \
    Tools/Integration9A.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция integration-9a"
    exit 1
fi

echo "== Реальная проверка (YouTube, короткое публичное видео)"
./build/verify/integration-9a
