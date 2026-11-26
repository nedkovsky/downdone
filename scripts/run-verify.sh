#!/bin/bash
# run-verify.sh — компиляция и запуск всех автономных проверок DownDone.
#
# Каждый инструмент компилируется вместе с Needed исходными файлами
# (без GUI). Список поддерживается рядом с этапом: новые файлы
# добавляются в CORE/EXTRAS, а не в README.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p build/verify

MODELS=(
    DownDone/Models/RemoteFile.swift
    DownDone/Models/RemoteConnection.swift
    DownDone/Models/Provider.swift
    DownDone/Models/StorageConnection.swift
    DownDone/Models/StorageItem.swift
    DownDone/Models/ResolvedLink.swift
    DownDone/Models/DownloadEngineKind.swift
    DownDone/Models/DownloadJob.swift
    DownDone/Models/Account.swift
    DownDone/Models/PublicResource.swift
    DownDone/Models/SidebarDestination.swift
    DownDone/Models/BentoNavigation.swift
    DownDone/Models/MediaMetadata.swift
    DownDone/Models/TorrentMetadata.swift
    DownDone/Models/P2PShareModels.swift
)

SERVICES_CORE=(
    DownDone/Services/RcloneError.swift
    DownDone/Services/RcloneLocator.swift
    DownDone/Services/Platform/DependencyLocating.swift
    DownDone/Services/Platform/ProcessRunning.swift
    DownDone/Services/DependencyCatalog.swift
    DownDone/Services/MachOArchitecture.swift
    DownDone/Services/DependencyManager.swift
    DownDone/Services/ProcessRunner.swift
    DownDone/Services/RcloneService.swift
    DownDone/Services/SleepPreventer.swift
    DownDone/Services/Platform/SleepProtection.swift
    DownDone/Services/RcloneRCClient.swift
    DownDone/Services/KeychainStore.swift
    DownDone/Services/Platform/SecretStore.swift
    DownDone/Services/CloudProviderProfiles.swift
    DownDone/Services/CloudOAuthService.swift
    DownDone/Services/RcloneRemoteConfig.swift
    DownDone/Services/CloudCredentialCoordinator.swift
    DownDone/Services/CloudPublicResolvers.swift
    DownDone/Services/CloudPublicDownloadEngine.swift
    DownDone/Services/OneDriveDriveInfo.swift
    DownDone/Services/LinkClipboardExtractor.swift
    DownDone/ViewModels/LinkDownloadViewModel.swift
    DownDone/Services/AppAccountStore.swift
    DownDone/Services/Platform/ApplicationPaths.swift
    DownDone/Services/SecureRcloneConfig.swift
    DownDone/Services/AccountManager.swift
    DownDone/Services/ProviderRegistry.swift
    DownDone/Services/YandexLinkResolver.swift
    DownDone/Services/StorageBrowserAdapter.swift
    DownDone/Services/DownloadHistoryStore.swift
    DownDone/Services/RcloneRuntimeSession.swift
    DownDone/Services/DownloadEngine.swift
    DownDone/Services/RcloneDownloadEngine.swift
    DownDone/Services/PublicDownloadEngineAdapter.swift
    DownDone/Services/PublicURLPolicy.swift
    DownDone/Services/YandexPublicAPI.swift
    DownDone/Services/PublicDownloadEngine.swift
    DownDone/Services/DownloadManager.swift
    DownDone/Services/LinkResolver.swift
    DownDone/Services/HTTPURLPolicy.swift
    DownDone/Services/HTTPProbeClient.swift
    DownDone/Services/HTTPResolver.swift
    DownDone/Services/BrowserDownloadResolver.swift
    DownDone/Services/Aria2Locator.swift
    DownDone/Services/Aria2RPCClient.swift
    DownDone/Services/Aria2SafeProxy.swift
    DownDone/Services/Aria2DownloadEngine.swift
    DownDone/Services/MediaMetadataParser.swift
    DownDone/Services/MediaCookieStore.swift
    DownDone/Services/MediaLinkResolver.swift
    DownDone/Services/YTDLPService.swift
    DownDone/Services/YTDLPDownloadEngine.swift
    DownDone/Services/MediaComponentUpdater.swift
    DownDone/Services/TorrentBencode.swift
    DownDone/Services/TorrentPathPolicy.swift
    DownDone/Services/TorrentMagnet.swift
    DownDone/Services/TorrentMetadataParser.swift
    DownDone/Services/TorrentMetadataService.swift
    DownDone/Services/TorrentSessionStore.swift
    DownDone/Services/TorrentPorts.swift
    DownDone/Services/TorrentSettings.swift
    DownDone/Services/TorrentDownloadEngine.swift
    DownDone/Services/TorrentControlFile.swift
    DownDone/Services/TorrentCreator.swift
    DownDone/Services/TorrentShareSessionManager.swift
    DownDone/Services/P2PCryptoProtocol.swift
    DownDone/Services/P2PFileManifest.swift
    DownDone/Services/P2PTransport.swift
    DownDone/Services/P2PLibDataChannelTransport.swift
    DownDone/Services/P2PSignalingClient.swift
    DownDone/Services/P2PTransferCore.swift
    DownDone/Services/P2PShareSessionManager.swift
    DownDone/Services/P2PShareLinkResolver.swift
    DownDone/Services/P2PDownloadEngine.swift
    DownDone/Utilities/SecureFiles.swift
    DownDone/Utilities/Formatters.swift
    DownDone/Utilities/Localization.swift
)

BROWSER_CORE=(
    DownDone/Services/WebKitDownloadEngine.swift
    DownDone/Services/BrowserSessionManager.swift
    DownDone/Services/Platform/BrowserSessionProvider.swift
)

APP_MODEL=(
    DownDone/ViewModels/AppModel.swift
    DownDone/ViewModels/PublicLinkViewModel.swift
    DownDone/ViewModels/MyDiskViewModel.swift
    DownDone/ViewModels/ConnectionsViewModel.swift
)

finish=0

run_tool() {
    local name="$1"; shift
    local tool_sources=("$@")
    echo
    echo "================================================================"
    echo "== $name"
    echo "================================================================"
    local compile_log
    compile_log="$(mktemp)"
    if ! swiftc -swift-version 6 -O -o "build/verify/$name" "${tool_sources[@]}" >"$compile_log" 2>&1; then
        echo "FAIL: компиляция $name"
        head -30 "$compile_log"
        rm -f "$compile_log"
        finish=1
        return
    fi
    if [[ -s "$compile_log" ]]; then
        head -20 "$compile_log"
    fi
    rm -f "$compile_log"
    if ! "./build/verify/$name"; then
        echo "FAIL: $name"
        finish=1
    else
        echo "OK: $name"
    fi
}

ALL_CORE=("${MODELS[@]}" "${SERVICES_CORE[@]}")

# 1. Сервисный слой rclone и поиск компонентов
run_tool verify-rclone \
    Tools/VerifyRclone.swift \
    "${ALL_CORE[@]}"

# 2. AppModel + браузеры хранилищ + статусы подключений
run_tool verify-appmodel \
    Tools/VerifyAppModel.swift \
    "${ALL_CORE[@]}" \
    "${BROWSER_CORE[@]}" \
    "${APP_MODEL[@]}"

# 3. Загрузки, очередь, прогресс, отмена, история
run_tool verify-downloads \
    Tools/VerifyDownloads.swift \
    "${ALL_CORE[@]}"

# 4. Аккаунты, Keychain, временные конфиги, история
run_tool verify-accounts-history \
    Tools/VerifyAccountsHistory.swift \
    "${ALL_CORE[@]}" \
    DownDone/ViewModels/MyDiskViewModel.swift

# 5. Публичные ссылки, API, Range, вложенные папки
run_tool verify-public \
    Tools/VerifyPublic.swift \
    "${ALL_CORE[@]}"

# 6. Провайдеры, StorageConnection, resolver и универсальные задания
run_tool verify-stage4 \
    Tools/VerifyStage4.swift \
    "${ALL_CORE[@]}"

# 7. HTTP resolver, aria2, Range, докачка и очередь
run_tool verify-http \
    Tools/VerifyHTTP.swift \
    "${ALL_CORE[@]}" \
    DownDone/Services/WebKitDownloadEngine.swift \
    DownDone/ViewModels/PublicLinkViewModel.swift

# 8. Изолированный браузер и WebKit-движок
run_tool verify-browser \
    Tools/VerifyBrowser.swift \
    "${ALL_CORE[@]}" \
    "${BROWSER_CORE[@]}"

# 9. DependencyManager, каталог компонентов, Mach-O
run_tool verify-components \
    Tools/VerifyComponents.swift \
    DownDone/Utilities/Localization.swift \
    DownDone/Services/DependencyCatalog.swift \
    DownDone/Services/DependencyManager.swift \
    DownDone/Services/MachOArchitecture.swift \
    DownDone/Services/ProcessRunner.swift \
    DownDone/Services/Platform/ProcessRunning.swift \
    DownDone/Services/Platform/DependencyLocating.swift

# 10. Этап 7A: Google Drive, Dropbox, OneDrive
run_tool verify-7a \
    Tools/Verify7A.swift \
    "${ALL_CORE[@]}"

# 11. Этап 7A.1:координатор credentials,параллельность,refresh и жизненный цикл
run_tool verify-7a1 \
    Tools/Verify7A1.swift \
    "${ALL_CORE[@]}"

# 12. Этап 7A.2:single-flight refresh,версии,отмены и независимость аккаунтов
run_tool verify-7a2 \
    Tools/Verify7A2.swift \
    "${ALL_CORE[@]}"

# 13. Этап 7A.3:fail-closed OAuth и длительные операции
run_tool verify-7a3 \
    Tools/Verify7A3.swift \
    "${ALL_CORE[@]}"

# 13а. Этап 7A.4: OAuth B-1/B-2/B-3 (сериализация по аккаунту, auth-retry,
#      in-flight checkpointing, exponential backoff и сохранение ошибки UI)
run_tool verify-7a4 \
    Tools/Verify7A4.swift \
    "${ALL_CORE[@]}" \
    DownDone/ViewModels/MyDiskViewModel.swift

# 14. Этап 7B:публичные ссылки Google Drive,Dropbox,OneDrive
run_tool verify-7b \
    Tools/Verify7B.swift \
    "${ALL_CORE[@]}" \
    DownDone/ViewModels/PublicLinkViewModel.swift \
    DownDone/Services/WebKitDownloadEngine.swift \
    DownDone/Services/BrowserSessionManager.swift \
    DownDone/Services/Platform/BrowserSessionProvider.swift

# 15. Этап 8:кнопка «Ссылка»,буфер обмена,компактное окно
run_tool verify-8 \
    Tools/Verify8.swift \
    "${ALL_CORE[@]}"

# 16. Этап 8.1:миграция Keychain service и защита от повторных чтений
run_tool verify-8a \
    Tools/Verify8A.swift \
    "${ALL_CORE[@]}"

# 17. Этап 9A:yt-dlp/FFmpeg/QuickJS, медиаметаданные, форматы, безопасность
run_tool verify-9a \
    Tools/Verify9A.swift \
    "${ALL_CORE[@]}" \
    DownDone/ViewModels/MyDiskViewModel.swift

# 18. Этап 9A.1:сайдбар «Вставить», cookies-фильтрация/очистка,
#     фактическая проверка FFprobe, замеры производительности
run_tool verify-9a1 \
    Tools/Verify9A1.swift \
    "${ALL_CORE[@]}" \
    "${BROWSER_CORE[@]}" \
    "${APP_MODEL[@]}"

# 19. Этап 9A.2:Keychain update/ACL, подписи, кеш метаданных,
#     fallback и неполные метаданные
run_tool verify-9a2 \
    Tools/Verify9A2.swift \
    "${ALL_CORE[@]}"

# 20. Этап 10:BitTorrent, magnet/.torrent, выбор файлов, пауза,
#     очередь, безопасность RPC и приватность истории
run_tool verify-10 \
    Tools/Verify10.swift \
    "${ALL_CORE[@]}"

# 21. Этап 10.1:кнопка «Torrent…» в сайдбаре, изоляция от буфера,
#     выбор .torrent и сохранение поведения «Вставить»
run_tool verify-10a \
    Tools/Verify10A.swift \
    "${ALL_CORE[@]}" \
    "${BROWSER_CORE[@]}" \
    "${APP_MODEL[@]}"

# 22. Этап 10.2:обобщённая пауза/возобновление файловых движков,
#     защита постобработки yt-dlp, удаление и очистка проблемных заданий
run_tool verify-10b \
    Tools/Verify10B.swift \
    "${ALL_CORE[@]}" \
    DownDone/Services/WebKitDownloadEngine.swift

# 22а. Этап 10.3: BitTorrent B-10-1..B-10-5 (seeding, сетевая изоляция/DNS rebinding,
#      повторное добавление и control-файлы, DHT6/ручные порты/доп. трекеры и web seeds,
#      очистка приватного кеша метаданных)
run_tool verify-10c \
    Tools/Verify10C.swift \
    "${ALL_CORE[@]}" \
    DownDone/ViewModels/MyDiskViewModel.swift

# 23. Этап 11C:нативная прямая P2P-передача (крипто-паритет, InMemory-передачи,
#     resume + tailHash, TOCTOU, защита путей, preview-safe resolver, 0600 resume)
run_tool verify-11c \
    Tools/Verify11C.swift \
    "${ALL_CORE[@]}"

# 24. Этап 11G:Torrent-файл (без сайта) — bencode encoder, TorrentCreator,
#     round-trip метаданных, защита симлинков и локальная раздача через aria2c
run_tool verify-11g \
    Tools/Verify11G.swift \
    "${ALL_CORE[@]}"

# 25. Локализация: Localizable.xcstrings, мгновенное переключение en/ru, плюрализация
run_tool verify-l10n \
    Tools/VerifyLocalization.swift \
    "${ALL_CORE[@]}"

echo
echo "================================================================"
if [[ $finish -eq 0 ]]; then
    echo "ВСЕ ИНСТРУМЕНТЫ ПРОЙДЕНЫ"
else
    echo "ЕСТЬ ПРОВАЛЕННЫЕ ПРОВЕРКИ"
    exit 1
fi
