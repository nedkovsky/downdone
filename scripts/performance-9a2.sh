#!/bin/bash
# performance-9a2.sh — реальные замеры кеша метаданных, TTL, cache miss,
# fallback и ограниченного режима Facebook. Не входит в run-verify.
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

echo "== Компиляция performance-9a2"
if ! swiftc -swift-version 6 -O -o "$verify_dir/performance-9a2" \
    Tools/Performance9A2.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция performance-9a2"
    exit 1
fi

echo "== Реальные замеры 9A.2"
"$verify_dir/performance-9a2"
