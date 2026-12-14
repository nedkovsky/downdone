#!/bin/bash
# integration-9a2.sh — реальная проверка ограниченного режима метаданных:
# публичное видео Facebook без vcodec/acodec/разрешения. Не входит в run-verify.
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

echo "== Компиляция integration-9a2"
if ! swiftc -swift-version 6 -O -o "$verify_dir/integration-9a2" \
    Tools/Integration9A2.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция integration-9a2"
    exit 1
fi

echo "== Реальная проверка (Facebook, неполные метаданные)"
"$verify_dir/integration-9a2"
