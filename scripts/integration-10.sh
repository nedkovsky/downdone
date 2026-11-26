#!/bin/bash
# integration-10.sh — реальная проверка этапа 10 на локальном контролируемом
# пире. Не входит в run-verify: поднимает aria2-сидер, HTTP-трекер,
# тестовый HTTP-сервер и скачивает только локальные легальные данные.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p build/verify

LAB="$(mktemp -d "${TMPDIR:-/tmp}/DownDone-integration10.XXXXXX")"
TRACKER_PID=""
SMALL_SEED_PID=""
BIG_SEED_PID=""
HTTP_PID=""

cleanup() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    [[ -n "$SMALL_SEED_PID" ]] && kill "$SMALL_SEED_PID" 2>/dev/null
    [[ -n "$BIG_SEED_PID" ]] && kill "$BIG_SEED_PID" 2>/dev/null
    [[ -n "$TRACKER_PID" ]] && kill "$TRACKER_PID" 2>/dev/null
    rm -rf "$LAB"
}
trap cleanup EXIT

echo "== Подготовка локальных торрентов"
python3 scripts/torrent-test-fixtures.py "$LAB" || exit 1

ARIA2="$REPO_ROOT/dist/DownDone.app/Contents/Helpers/aria2c"
if [[ ! -x "$ARIA2" ]]; then
    echo "FAIL: нет $ARIA2 (сначала соберите dist)"
    exit 1
fi

echo "== Запуск трекера и сидеров"
python3 scripts/torrent-test-tracker.py 6969 6998 6999 >"$LAB/tracker.log" 2>&1 &
TRACKER_PID=$!

"$ARIA2" --dir="$LAB/small-seed" --torrent-file="$LAB/DownDoneSmall.torrent" \
    --listen-port=6998 --dht-listen-port=6997 --enable-dht=false \
    --bt-enable-lpd=false --seed-ratio=0 --seed-time=120 --check-integrity=true \
    --console-log-level=error --summary-interval=0 --show-console-readout=false \
    >"$LAB/small-seed.log" 2>&1 &
SMALL_SEED_PID=$!

"$ARIA2" --dir="$LAB/big-seed" --torrent-file="$LAB/DownDoneBig.torrent" \
    --listen-port=6999 --dht-listen-port=6996 --enable-dht=false \
    --bt-enable-lpd=false --seed-ratio=0 --seed-time=120 --check-integrity=true \
    --console-log-level=error --summary-interval=0 --show-console-readout=false \
    >"$LAB/big-seed.log" 2>&1 &
BIG_SEED_PID=$!

python3 Tools/http_test_server.py >"$LAB/http.log" 2>&1 &
HTTP_PID=$!
for _ in $(seq 1 50); do
    if grep -q '^PORT=' "$LAB/http.log" 2>/dev/null; then break; fi
    sleep 0.1
done
PORT="$(awk -F= '/^PORT=/{print $2; exit}' "$LAB/http.log")"
HTTP_SHA="$(awk -F= '/^SHA256=/{print $2; exit}' "$LAB/http.log")"
if [[ -z "$PORT" || -z "$HTTP_SHA" ]]; then
    echo "FAIL: локальный HTTP-сервер не запустился"
    exit 1
fi

sleep 2

echo "== Компиляция integration-10"
SOURCES=(
    DownDone/Models/*.swift
    DownDone/Services/*.swift
    DownDone/Services/Platform/*.swift
    DownDone/Utilities/*.swift
)
if ! swiftc -swift-version 6 -Onone -o build/verify/integration-10 \
    Tools/Integration10.swift "${SOURCES[@]}"; then
    echo "FAIL: компиляция integration-10"
    exit 1
fi

echo "== Реальная проверка (локальный сидер, HTTP-трекер, HTTP-сервер)"
./build/verify/integration-10 "$LAB" "$PORT" "$HTTP_SHA"
status=$?
if [[ $status -ne 0 ]]; then
    echo "--- small seed log"; tail -20 "$LAB/small-seed.log"
    echo "--- big seed log"; tail -20 "$LAB/big-seed.log"
    echo "--- tracker log"; tail -20 "$LAB/tracker.log"
    exit $status
fi
