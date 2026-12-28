#!/bin/bash
set -euo pipefail
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--cursors" ) ]]; then
  echo "Usage: $0 [--cursors]" >&2
  exit 2
fi
cd "$(dirname "$0")/.."
source scripts/verify-core-sources.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/dd-bench-delta.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM HUP
vendor="$PWD/Vendor/WebRTC"
if [[ $(uname -m) == x86_64 ]]; then vendor="$vendor/x86_64"; fi
sources=()
for file in "${MODELS[@]}" "${SERVICES_CORE[@]}" Tools/BenchZoneDelta.swift; do
  mkdir -p "$work/$(dirname "$file")"
  cp "$file" "$work/$file"
  if [[ $file != Tools/* ]]; then sources+=("$work/$file"); fi
done
swiftc -j 5 -swift-version 6 -D DEBUG -O -DDOWNDONE_WEBRTC_LINKED \
  -I "$PWD/Vendor/WebRTC/include" -L "$vendor" -F "$vendor" -ldatachannel -lc++ \
  -framework OpenSSL -Xlinker -rpath -Xlinker "$vendor" \
  -o "$work/bench" "$work/Tools/BenchZoneDelta.swift" "${sources[@]}"
for count in 100 1000 10000; do
  node --input-type=module - "$work/bench" "$count" "$@" <<'EOF'
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createSignalingServer } from './Server/signaling/src/server.mjs';
const server = createSignalingServer({ iceServers: [] });
const { port } = await server.start(0, '127.0.0.1');
const proc = spawn(process.argv[2], [String(port), ...process.argv.slice(3)], { stdio: ['ignore', 'inherit', 'inherit'] });
const timer = setTimeout(() => proc.kill('SIGKILL'), 150_000);
let code;
try { [code] = await once(proc, 'exit'); }
finally { clearTimeout(timer); await server.stop(); }
if (code !== 0) process.exit(code ?? 1);
EOF
done
