#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
verify_dir="$(mktemp -d "${TMPDIR:-/tmp}/downdone-verify.XXXXXXXX")" || exit 1
trap 'rm -rf -- "$verify_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
swiftc -swift-version 6 -module-cache-path "$verify_dir/ModuleCache.noindex" \
    -o "$verify_dir/verify-keychain-relocation" Tools/VerifyKeychainRelocation.swift \
    DownDone/Services/KeychainStore.swift DownDone/Services/Platform/SecretStore.swift \
    DownDone/Utilities/Localization.swift
"$verify_dir/verify-keychain-relocation" "${1:-dist/DownDone.app}"
