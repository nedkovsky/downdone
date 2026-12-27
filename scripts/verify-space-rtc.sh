#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/verify-core-sources.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
vendor="$PWD/Vendor/WebRTC"
if [[ $(uname -m) == x86_64 ]]; then vendor="$vendor/x86_64"; fi
# Both processes must use the same sources even when development continues during compilation.
sources=()
for file in "${MODELS[@]}" "${SERVICES_CORE[@]}" Tools/VerifySpace{Host,Guest}.swift; do
  mkdir -p "$work/$(dirname "$file")"
  cp "$file" "$work/$file"
  if [[ $file != Tools/* ]]; then sources+=("$work/$file"); fi
done
for role in Host Guest; do
  swiftc -j 5 -swift-version 6 -D DEBUG -Onone -DDOWNDONE_WEBRTC_LINKED \
    -I "$PWD/Vendor/WebRTC/include" -L "$vendor" -F "$vendor" -ldatachannel -lc++ \
    -framework OpenSSL -Xlinker -rpath -Xlinker "$vendor" \
    -o "$work/$role" "$work/Tools/VerifySpace$role.swift" "${sources[@]}"
done
node Server/signaling/test/verify-space-rtc.mjs "$work/Host" "$work/Guest"
