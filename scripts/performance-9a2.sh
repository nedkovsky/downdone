#!/bin/bash
# performance-9a2.sh — реальные замеры кеша метаданных, TTL, cache miss,
# fallback и ограниченного режима Facebook. Не входит в run-verify.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p build/verify

SOURCES=(
    DownDone/Models/*.swift
    DownDone/Services/*.swift
    DownDone/Services/Platform/*.swift
    DownDone/Utilities/*.swift
    DownDone/ViewModels/MyDiskViewModel.swift
    DownDone/ViewModels/LinkDownloadViewModel.swift
)

echo "== Компиляция performance-9a2"
if ! swiftc -swift-version 6 -O -o build/verify/performance-9a2 \
    Tools/Performance9A2.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция performance-9a2"
    exit 1
fi

echo "== Реальные замеры 9A.2"
./build/verify/performance-9a2
