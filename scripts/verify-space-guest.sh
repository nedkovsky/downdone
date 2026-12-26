#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/verify-core-sources.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -j 5 -swift-version 6 -D DEBUG -Onone -o "$work/guest" Tools/VerifySpaceGuest.swift "${MODELS[@]}" "${SERVICES_CORE[@]}"
node Server/signaling/test/verify-space-guest.mjs "$work/guest"
