#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/verify
swiftc -swift-version 6 -module-cache-path build/ModuleCache.noindex \
    -o build/verify/verify-keychain-relocation Tools/VerifyKeychainRelocation.swift \
    DownDone/Services/KeychainStore.swift DownDone/Services/Platform/SecretStore.swift \
    DownDone/Utilities/Localization.swift
build/verify/verify-keychain-relocation "${1:-dist/DownDone.app}"
