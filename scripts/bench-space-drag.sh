#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/verify-core-sources.sh

usage() {
  echo "Usage: $0 [contention|geometry|load-100|load-1000|load-10000|file-load-10000 ...]" >&2
  exit 2
}

STAGES=()
if [[ $# -eq 0 ]]; then
  STAGES=("contention" "geometry" "load-100" "load-1000" "load-10000" "file-load-10000")
else
  for arg in "$@"; do
    case "$arg" in
      contention|geometry|load-100|load-1000|load-10000|file-load-10000)
        STAGES+=("$arg")
        ;;
      *)
        usage
        ;;
    esac
  done
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/dd-bench-space-drag.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM HUP
export TMPDIR="$work/"

vendor="$PWD/Vendor/WebRTC"
if [[ $(uname -m) == x86_64 ]]; then vendor="$vendor/x86_64"; fi

sources=()
for file in "${MODELS[@]}" "${SERVICES_CORE[@]}" Tools/BenchSpaceDrag.swift; do
  mkdir -p "$work/$(dirname "$file")"
  cp "$file" "$work/$file"
  if [[ $file != Tools/* ]]; then sources+=("$work/$file"); fi
done

swiftc -j 5 -swift-version 6 -D DEBUG -O -DDOWNDONE_WEBRTC_LINKED \
  -I "$PWD/Vendor/WebRTC/include" -L "$vendor" -F "$vendor" -ldatachannel -lc++ \
  -framework OpenSSL -Xlinker -rpath -Xlinker "$vendor" \
  -o "$work/bench-space-drag" "$work/Tools/BenchSpaceDrag.swift" "${sources[@]}"

run_stage() {
  local stage="$1"
  shift
  node --input-type=module - "$work/bench-space-drag" "$@" <<'EOF'
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createSignalingServer } from './Server/signaling/src/server.mjs';

const bin = process.argv[2];
const stageArgs = process.argv.slice(3);

const server = createSignalingServer({
  iceServers: [],
  pingIntervalMs: 0,
  sweepIntervalMs: 0,
  logger: () => {},
  rateLimits: {
    sessionCreate: { windowMs: 60_000, max: 200 },
    spaceCreate: { windowMs: 60_000, max: 200 },
    spaceJoin: { windowMs: 60_000, max: 200 },
    wsConnect: { windowMs: 60_000, max: 400 },
    wsAuth: { windowMs: 60_000, max: 400 },
    rest: { windowMs: 60_000, max: 1000 },
  },
});

const { port } = await server.start(0, '127.0.0.1');
const proc = spawn(bin, [String(port), ...stageArgs], { stdio: ['ignore', 'inherit', 'inherit'] });
const timer = setTimeout(() => {
  proc.kill('SIGKILL');
}, 240_000);

let code = 1;
try {
  [code] = await once(proc, 'exit');
} finally {
  clearTimeout(timer);
  await server.stop();
}
if (code !== 0) process.exit(code ?? 1);
EOF
}

for stage in "${STAGES[@]}"; do
  case "$stage" in
    contention)       run_stage "$stage" contention ;;
    geometry)         run_stage "$stage" geometry ;;
    load-100)         run_stage "$stage" load 100 ;;
    load-1000)        run_stage "$stage" load 1000 ;;
    load-10000)       run_stage "$stage" load 10000 ;;
    file-load-10000)  run_stage "$stage" file-load 10000 ;;
  esac
done
