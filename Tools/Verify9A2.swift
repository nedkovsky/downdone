import Foundation
import Security

/// verify-9a2: Keychain update/ACL, стабильная подпись, короткоживущий
/// кеш метаданных, fallback по format ID и неполные метаданные.
@main
struct Verify9A2 {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        print("================================================================")
        print("— Keychain: обновление без пересоздания, ACL, миграция")
        print("================================================================")

        await verifyKeychain(check)

        print("================================================================")
        print("— Подпись и designated requirements")
        print("================================================================")

        await verifySigning(check)

        print("================================================================")
        print("— Кеш метаданных: TTL, изоляция, инвалидация")
        print("================================================================")

        await verifyMetadataCache(check)

        print("================================================================")
        print("— Fallback при недоступном format ID")
        print("================================================================")

        verifyRetryPolicy(check)

        print("================================================================")
        print("— Неполные метаданные (Facebook-подобные форматы)")
        print("================================================================")

        await verifyIncompleteMetadata(check)

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 9A.2 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    // MARK: - Keychain

    @MainActor
    private static func verifyKeychain(_ check: @MainActor (Bool, String) -> Void) async {
        let service = "com.denbych.DownDone.verify9a2.\(UUID().uuidString)"
        let account = UUID()
        let store = KeychainStore(service: service)
        defer {
            try? store.deleteToken(for: account)
            var q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account.uuidString
            ]
            q[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
            _ = SecItemDelete(q as CFDictionary)
        }

        do {
            try store.saveToken("test-token-a", for: account)
            check(try store.readToken(for: account) == "test-token-a",
                  "1. Тестовая запись создана и прочитана")
            check(itemCount(service: service, account: account) == 1,
                  "2. Дубликатов нет")

            let aclBefore = aclPaths(service: service, account: account)
            try store.saveToken("test-token-b", for: account)
            check(try store.readToken(for: account) == "test-token-b",
                  "3. Существующая запись обновлена")
            check(itemCount(service: service, account: account) == 1,
                  "4. Обновление не создало дубликат")
            let aclAfter = aclPaths(service: service, account: account)
            check(!aclBefore.isEmpty && aclBefore == aclAfter,
                  "5. ACL существующей записи не изменён")

            // Повторная запись того же значения не должна создавать запись.
            try store.saveToken("test-token-b", for: account)
            check(itemCount(service: service, account: account) == 1,
                  "6. Повторная запись не создаёт дубликат")

            try store.deleteToken(for: account)
            check((try store.readToken(for: account)) == nil,
                  "7. Тестовая запись удалена")
            check(itemCount(service: service, account: account) == 0,
                  "7a. После удаления записей нет")
        } catch {
            check(false, "1. Тестовая Keychain-запись: \(error.localizedDescription)")
        }

        // Ошибка доступа не должна трактоваться как отсутствие записи.
        var saveCalls = 0
        let failed = KeychainMigration.migrate(
            accountID: account,
            readPrimary: { throw KeychainError(status: errSecAuthFailed) },
            readLegacy: { "legacy" },
            savePrimary: { _ in saveCalls += 1 },
            verifyPrimary: { "legacy" }
        )
        if case .failed = failed {
            check(saveCalls == 0, "8. Ошибка доступа не приводит к перезаписи")
        } else {
            check(false, "8. Ошибка доступа не трактуется как отсутствие")
        }

        // Одноразовая миграция: идемпотентность и флаг.
        var primary: String? = nil
        var legacyRead = 0
        var saveCount = 0
        let first = KeychainMigration.migrate(
            accountID: account,
            readPrimary: { primary },
            readLegacy: { legacyRead += 1; return "legacy-token" },
            savePrimary: { primary = $0; saveCount += 1 },
            verifyPrimary: { primary }
        )
        check(first == .migrated && saveCount == 1,
              "9. Legacy-запись перенесена один раз")
        let second = KeychainMigration.migrate(
            accountID: account,
            readPrimary: { primary },
            readLegacy: { legacyRead += 1; return "legacy-token" },
            savePrimary: { _ in saveCount += 1 },
            verifyPrimary: { primary }
        )
        check(second == .alreadyPresent && saveCount == 1 && legacyRead == 1,
              "9a. Повторная миграция не перезаписывает и не читает legacy повторно")

        let suite = "verify9a2-migration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let gate = KeychainMigrationGate(defaults: defaults)
        check(gate.shouldAttempt(), "10. Флаг миграции изначально пуст")
        gate.markCompleted()
        check(!gate.shouldAttempt(), "10a. Флаг миграции идемпотентен")
        defaults.removePersistentDomain(forName: suite)

        // Координатор не пишет неизменившиеся credentials и сохраняет
        // generation/version при обновлении.
        let coordinatorStore = CountingSecretStore()
        let coordinator = CloudCredentialCoordinator(store: coordinatorStore)
        let originalToken = tokenJSON("access-1")
        let credentials = CloudAccountCredentials(tokenJSON: originalToken)
        do {
            let lease = try await coordinator.beginOperation(
                appAccountID: account,
                initial: credentials
            )
            await coordinator.endOperation(lease, refreshedToken: originalToken)
            check(coordinatorStore.saveCount == 0,
                  "10b. Неизменившиеся credentials не записываются")

            let changedToken = tokenJSON("access-2")
            await coordinator.endOperation(lease, refreshedToken: changedToken)
            check(coordinatorStore.saveCount == 1,
                  "10c. Изменённый токен записан один раз")

            let lease2 = try await coordinator.beginOperation(
                appAccountID: account,
                initial: credentials
            )
            let reconnectCredentials = CloudAccountCredentials(tokenJSON: tokenJSON("access-3"))
            try await coordinator.reconnect(appAccountID: account, credentials: reconnectCredentials)
            let savesAfterReconnect = coordinatorStore.saveCount
            await coordinator.endOperation(lease2, refreshedToken: tokenJSON("stale-4"))
            check(coordinatorStore.saveCount == savesAfterReconnect,
                  "10d. Устаревший lease после переподключения не перезаписывает credentials")
        } catch {
            check(false, "10b–10d. Координатор credentials: \(error.localizedDescription)")
        }
    }

    private static func tokenJSON(_ access: String) -> String {
        let expiry = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        return "{\"access_token\":\"\(access)\",\"expiry\":\"\(expiry)\"}"
    }

    // MARK: - Signing

    @MainActor
    private static func verifySigning(_ check: @MainActor (Bool, String) -> Void) async {
        let project = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let pbx = project.appendingPathComponent("DownDone.xcodeproj/project.pbxproj")
        if let text = try? String(contentsOf: pbx, encoding: .utf8) {
            check(text.contains("CODE_SIGN_IDENTITY = \"Apple Development\""),
                  "11. Проект подписывается Apple Development")
            check(!text.contains("CODE_SIGN_IDENTITY = \"-\""),
                  "11a. Ad-hoc identity не используется в проекте")
        } else {
            check(false, "11. Не удалось прочитать project.pbxproj")
        }

        let apps: [(String, String)] = [
            ("Debug", "build/Build/Products/Debug/DownDone.app"),
            ("Release", "build/Build/Products/Release/DownDone.app"),
            ("dist", "dist/DownDone.app")
        ]
        var requirementsBySigner: [String: Set<String>] = [:]
        for (label, relative) in apps {
            let path = project.appendingPathComponent(relative).path
            guard FileManager.default.fileExists(atPath: path) else {
                print("SKIP: \(label) app отсутствует — проверка требования только для собранных артефактов")
                continue
            }
            let result = await runCodesign(path)
            let requirement = result.requirement
            if result.isAdHoc {
                check(label != "Debug" && requirement.lowercased().contains("cdhash"),
                      "12. \(label): ad-hoc выпуск идентифицируется хешем подписанного кода")
                continue
            }
            requirementsBySigner[result.signer, default: []].insert(requirement)
            check(!requirement.isEmpty && !requirement.lowercased().contains("cdhash"),
                  "12. \(label): designated requirement без cdhash")
            check(result.team == "C2CZ862PD8",
                  "12a. \(label): TeamIdentifier сохранён")
        }
        check(requirementsBySigner.values.allSatisfy { $0.count == 1 },
              "13. Сборки с общей подписью имеют одинаковый designated requirement")
    }

    @MainActor
    private static func runCodesign(_ path: String) async -> (requirement: String, team: String, signer: String, isAdHoc: Bool) {
        let result = try? await ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["-d", "-r-", "--verbose=2", path],
            timeout: 20,
            environment: ["PATH": "/usr/bin:/bin"]
        )
        let text = (result?.stdoutText ?? "") + "\n" + (result?.stderrText ?? "")
        let requirement = text
            .split(whereSeparator: \.isNewline)
            .first(where: { $0.contains("designated =>") })
            .map(String.init) ?? ""
        let team = text
            .split(whereSeparator: \.isNewline)
            .first(where: { $0.contains("TeamIdentifier=") })
            .map { $0.replacingOccurrences(of: "TeamIdentifier=", with: "") } ?? ""
        let signer = text.split(whereSeparator: \.isNewline).first { $0.hasPrefix("Authority=") }
        return (requirement, team, signer.map(String.init) ?? "", text.contains("Signature=adhoc"))
    }

    // MARK: - Metadata cache

    @MainActor
    private static func verifyMetadataCache(_ check: @MainActor (Bool, String) -> Void) async {
        check(MediaMetadataCache.defaultTTL == 60,
              "13a. TTL кеша по умолчанию 60 секунд")
        check(MediaMetadataCache.defaultMaxEntries == 8
                && MediaMetadataCache.defaultMaxTotalFormats == 1_500,
              "13b. Ограничения кеша заданы")
        let clock = ClockBox(1_000)
        let cache = MediaMetadataCache(
            ttl: 60,
            maxEntries: 2,
            maxTotalFormats: 6,
            now: { clock.value }
        )
        let urlA = URL(string: "https://www.youtube.com/watch?v=cache-a")!
        let urlB = URL(string: "https://www.youtube.com/watch?v=cache-b")!
        let metadata = makeMetadata(url: urlA, formats: [completeFormat(1080), completeFormat(720)])
        let context = "youtube:0"

        cache.store(metadata, url: urlA, platform: .youtube, authContext: context)
        let hit = cache.lookup(url: urlA, platform: .youtube, authContext: context)
        check(hit != nil, "14. Cache hit по точной ссылке")
        check(hit?.thumbnailURL == nil, "14a. Обложка не попала в кеш")
        check(cache.lookup(url: urlB, platform: .youtube, authContext: context) == nil,
              "15. Другая ссылка не использует чужой снимок")
        check(cache.lookup(url: urlA, platform: .vimeo, authContext: context) == nil,
              "15a. Другая платформа не использует снимок")
        check(cache.lookup(url: urlA, platform: .youtube, authContext: "youtube:1") == nil,
              "15b. Другой контекст авторизации не использует снимок")

        clock.value += 61
        check(cache.lookup(url: urlA, platform: .youtube, authContext: context) == nil,
              "16. TTL 60 секунд истёк")

        clock.value += 1
        cache.store(metadata, url: urlA, platform: .youtube, authContext: context)
        cache.store(makeMetadata(url: urlB, formats: [completeFormat(720)]), url: urlB, platform: .youtube, authContext: context)
        let urlC = URL(string: "https://www.youtube.com/watch?v=cache-c")!
        cache.store(makeMetadata(url: urlC, formats: [completeFormat(480)]), url: urlC, platform: .youtube, authContext: context)
        check(cache.count <= 2, "17. Количество записей ограничено")

        cache.invalidate(url: urlB, platform: .youtube, authContext: context)
        check(cache.lookup(url: urlB, platform: .youtube, authContext: context) == nil,
              "17a. Инвалидация конкретной ссылки")
        cache.invalidate(platform: .youtube)
        check(cache.count == 0, "17b. Инвалидация платформы")

        // Контекст авторизации меняется при сохранении cookies.
        MediaAuthContext.resetForTests()
        let youtubeContext = MediaAuthContext.context(for: .youtube)
        MediaMetadataCache.shared.store(
            metadata,
            url: urlA,
            platform: .youtube,
            authContext: youtubeContext
        )
        check(MediaMetadataCache.shared.count > 0, "18. Снимок сохранён под текущим контекстом")
        MediaAuthContext.bump(for: .youtube)
        check(MediaMetadataCache.shared.lookup(
            url: urlA,
            platform: .youtube,
            authContext: MediaAuthContext.context(for: .youtube)
        ) == nil, "18a. Смена контекста авторизации инвалидирует снимок")

        // Реальный MediaCookieStore.save также инвалидирует.
        let suite = "verify9a2-cache-cookies-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let secret = CountingSecretStore()
        let cookieStore = MediaCookieStore(store: secret, defaults: defaults)
        MediaAuthContext.resetForTests()
        MediaMetadataCache.shared.store(
            metadata,
            url: urlA,
            platform: .youtube,
            authContext: MediaAuthContext.context(for: .youtube)
        )
        let cookieText = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tabc\n"
        try? cookieStore.save(cookies: cookieText, for: .youtube)
        check(MediaMetadataCache.shared.lookup(
            url: urlA,
            platform: .youtube,
            authContext: MediaAuthContext.context(for: .youtube)
        ) == nil, "18b. Импорт cookies инвалидирует кеш")
        MediaMetadataCache.shared.store(
            metadata,
            url: urlA,
            platform: .youtube,
            authContext: MediaAuthContext.context(for: .youtube)
        )
        try? cookieStore.delete(for: .youtube)
        check(MediaMetadataCache.shared.lookup(
            url: urlA,
            platform: .youtube,
            authContext: MediaAuthContext.context(for: .youtube)
        ) == nil, "18c. Удаление cookies инвалидирует кеш")
        defaults.removePersistentDomain(forName: suite)

        // Вставка из resolver доступна движку через точный URL.
        let localCache = MediaMetadataCache()
        let provider = StaticMetadataProvider(metadata: metadata, context: context)
        let resolver = MediaLinkResolver(service: provider, cache: localCache)
        do {
            let resolved = try await resolver.resolve(urlA)
            check(localCache.lookup(
                url: resolved.normalizedURL,
                platform: .youtube,
                authContext: context
            ) != nil, "19. Resolver заполняет кеш")
        } catch {
            check(false, "19. Resolver: \(error.localizedDescription)")
        }

        // Ограничение объёма по числу форматов.
        let small = MediaMetadataCache(ttl: 60, maxEntries: 8, maxTotalFormats: 3, now: { clock.value })
        small.store(makeMetadata(url: urlA, formats: [completeFormat(1080), completeFormat(720)]),
                    url: urlA, platform: .youtube, authContext: context)
        small.store(makeMetadata(url: urlB, formats: [completeFormat(1080), completeFormat(720)]),
                    url: urlB, platform: .youtube, authContext: context)
        check(small.count == 1, "20. Кеш ограничен по суммарному объёму форматов")
    }

    // MARK: - Retry

    private static func verifyRetryPolicy(_ check: (Bool, String) -> Void) {
        check(MediaDownloadRetryPolicy.shouldAnalyzeAgain(
            after: MediaError.formatUnavailable("x"),
            usedCache: true
        ), "21. Fallback разрешён для недоступного format ID")
        check(!MediaDownloadRetryPolicy.shouldAnalyzeAgain(
            after: MediaError.formatUnavailable("x"),
            usedCache: false
        ), "21a. Без кеша нет лишнего повторного анализа")
        check(!MediaDownloadRetryPolicy.shouldAnalyzeAgain(
            after: MediaError.downloadFailed("network"),
            usedCache: true
        ), "21b. Сетевая ошибка не запускает fallback")
        check(!MediaDownloadRetryPolicy.shouldAnalyzeAgain(
            after: CancellationError(),
            usedCache: true
        ), "21c. Отмена не запускает fallback")
        check(!MediaDownloadRetryPolicy.shouldAnalyzeAgain(
            after: MediaError.fileVerificationFailed("ffprobe"),
            usedCache: true
        ), "21d. Ошибка FFprobe не запускает fallback")

        let classified = MediaErrorClassifier.classify(
            stderr: "ERROR: [youtube] requested format is not available",
            platform: .youtube
        )
        check(classified.isFormatUnavailable, "22. Ошибка yt-dlp классифицирована как formatUnavailable")
        let withSecret = MediaErrorClassifier.sanitizedMessage(
            "ERROR: requested format is not available https://cdn.example/v?token=SECRET"
        )
        check(!withSecret.contains("SECRET") && withSecret.contains("<link>"),
              "22a. Диагностика не содержит CDN URL и токен")
    }

    // MARK: - Incomplete metadata

    @MainActor
    private static func verifyIncompleteMetadata(_ check: @MainActor (Bool, String) -> Void) async {
        let json = """
        {"title":"Facebook test","formats":[
          {"format_id":"sd","ext":"mp4","video_ext":"mp4","audio_ext":"none"},
          {"format_id":"hd","ext":"mp4","video_ext":"mp4","audio_ext":"none"}
        ]}
        """
        let url = URL(string: "https://www.facebook.com/watch/?v=1")!
        guard let metadata = try? MediaMetadataParser.parse(
            data: Data(json.utf8),
            requestedURL: url,
            platform: .facebook
        ) else {
            check(false, "23. Facebook-подобные форматы разобраны")
            return
        }
        check(metadata.formats.count == 2
                && metadata.formats.allSatisfy({ $0.videoState == .present && $0.audioState == .unknown }),
              "23. Наличие видео подтверждено, отсутствие аудио не выдумано")
        check(metadata.hasIncompleteVideoDetails, "23a. Определён ограниченный режим")
        let quality = metadata.videoQualityOptions()
        check(quality.count == 1
                && quality.first?.technicalDetailsKnown == false
                && quality.first?.title.contains("Maximum available") == true
                && quality.first?.title.contains("Unknown") != true,
              "24. Показано «Максимальное доступное» без выдуманного p")

        var options = MediaDownloadOptions()
        options.mode = .video
        check(options.availableContainers(for: metadata) == [.auto],
              "24a. Формат только «Авто»")
        guard let selection = try? MediaFormatSelector.select(metadata: metadata, options: options) else {
            check(false, "25. Выбор формата в ограниченном режиме")
            return
        }
        check(selection.formatExpression == "bv*+ba/b"
                && selection.outputContainer == nil
                && selection.isLimitedMetadata,
              "25. Ограниченный selector bv*+ba/b без выдуманного контейнера")
        check(selection.estimatedSize == nil, "25a. Размер не выдуман")

        let fakeStore = FakeMediaStore()
        let registry = ProviderRegistry(registerBuiltIns: false)
        registry.register(
            provider: ProviderRegistry.mediaProvider,
            resolver: MediaLinkResolver(
                service: StaticMetadataProvider(metadata: metadata, context: "youtube:0"),
                cache: MediaMetadataCache()
            )
        )
        let vm = LinkDownloadViewModel(registry: registry, cookieStore: fakeStore)
        vm.linkText = url.absoluteString
        await vm.resolveCurrentLink()
        check(vm.mediaQualityOptions.first?.title.contains("Maximum available") == true,
              "26. ViewModel показывает ограниченное качество")
        check(vm.estimatedSizeText == "Unknown", "26a. Размер «Неизвестен»")
        check(vm.availableContainers == [.auto], "26b. Формат «Авто»")
        check(vm.mediaWarnings.contains(where: { $0.contains("not declared") }),
              "26c. Есть пояснение о неполных характеристиках")
        _ = fakeStore

        // Неизвестный тип содержимого и фото не становятся видео.
        let unknown = """
        {"title":"unknown","formats":[{"format_id":"x","ext":"bin"}]}
        """
        do {
            _ = try MediaMetadataParser.parse(
                data: Data(unknown.utf8),
                requestedURL: url,
                platform: .facebook
            )
            check(false, "27. Неизвестный тип не считается видео")
        } catch {
            check(true, "27. Неизвестный тип не считается видео")
        }
        let photo = """
        {"title":"photo","formats":[{"format_id":"p","ext":"jpg","vcodec":"none","acodec":"none"}]}
        """
        do {
            _ = try MediaMetadataParser.parse(
                data: Data(photo.utf8),
                requestedURL: url,
                platform: .facebook
            )
            check(false, "27a. Фото не предлагается к скачиванию")
        } catch {
            check(true, "27a. Фото не предлагается к скачиванию")
        }

        // Смешанный набор: полноценное 1080p должно остаться обычным.
        let mixed = MediaMetadata(
            platform: .youtube,
            title: "mixed",
            author: nil,
            duration: nil,
            thumbnailURL: nil,
            webpageURL: url,
            extractorKey: "Youtube",
            formats: [completeFormat(1080), incompleteFormat()]
        )
        check(mixed.videoQualityOptions().contains(where: { $0.height == 1080 && $0.technicalDetailsKnown }),
              "28. Полноценные качества сохранены при частичном наборе")
        var strictOptions = MediaDownloadOptions()
        strictOptions.videoQualityHeight = 1080
        let strict = try? MediaFormatSelector.select(metadata: mixed, options: strictOptions)
        check(strict?.isLimitedMetadata == false, "28a. Конкретное качество остаётся строгим")

        // FFprobe: ограниченный режим проверяет видео и распознанный контейнер.
        let limitedMedia = ProbedMedia(
            streams: [
                ProbedMediaStream(type: "video", codec: "h264", width: 1280, height: 720, rotation: 0, isAttachedPicture: false),
                ProbedMediaStream(type: "audio", codec: "aac", width: nil, height: nil, rotation: 0, isAttachedPicture: false)
            ],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2"
        )
        check((try? MediaFileVerifier.verify(
            limitedMedia,
            options: options,
            selection: selection,
            actualExtension: "mp4"
        )) != nil, "29. FFprobe принимает ограниченный режим")
        let noVideo = ProbedMedia(
            streams: [ProbedMediaStream(type: "audio", codec: "aac", width: nil, height: nil, rotation: 0, isAttachedPicture: false)],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2"
        )
        check((try? MediaFileVerifier.verify(
            noVideo,
            options: options,
            selection: selection,
            actualExtension: "mp4"
        )) == nil, "29a. Отсутствие видео отклоняется")
        let badContainer = ProbedMedia(
            streams: limitedMedia.streams,
            formatName: "text/plain"
        )
        check((try? MediaFileVerifier.verify(
            badContainer,
            options: options,
            selection: selection,
            actualExtension: "mp4"
        )) == nil, "29b. Нераспознанный контейнер отклоняется")

        // Строгая проверка конкретного 1080p не ослаблена.
        let strictSelection = try? MediaFormatSelector.select(
            metadata: mixed,
            options: strictOptions
        )
        let wrongResolution = ProbedMedia(
            streams: [
                ProbedMediaStream(type: "video", codec: "h264", width: 1280, height: 720, rotation: 0, isAttachedPicture: false),
                ProbedMediaStream(type: "audio", codec: "aac", width: nil, height: nil, rotation: 0, isAttachedPicture: false)
            ],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2"
        )
        if let strictSelection {
            check((try? MediaFileVerifier.verify(
                wrongResolution,
                options: strictOptions,
                selection: strictSelection,
                actualExtension: "mp4"
            )) == nil, "30. Строгое качество по-прежнему проверяет разрешение")
        } else {
            check(false, "30. Строгий выбор 1080p")
        }

        // Аудио, заявленное выбранным форматом, обязано присутствовать.
        var audioGuaranteed = MediaDownloadOptions()
        audioGuaranteed.mode = .audio
        audioGuaranteed.audioFormat = .mp3
        let mp3Selection = MediaFormatSelection(
            videoFormat: nil,
            audioFormat: completeFormat(0, audioOnly: true),
            outputContainer: nil,
            expectedExtension: "mp3",
            formatExpression: "140",
            estimatedSize: nil,
            sizeIsApproximate: true,
            requiresRemux: false,
            requiresAudioConversion: true,
            warnings: []
        )
        let videoOnly = ProbedMedia(
            streams: [ProbedMediaStream(type: "video", codec: "h264", width: 1280, height: 720, rotation: 0, isAttachedPicture: false)],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2"
        )
        check((try? MediaFileVerifier.verify(
            videoOnly,
            options: audioGuaranteed,
            selection: mp3Selection,
            actualExtension: "mp3"
        )) == nil, "30a. Обязательная аудиодорожка проверяется")
    }

    // MARK: - Fixtures

    private static func completeFormat(_ height: Int, audioOnly: Bool = false) -> MediaFormat {
        MediaFormat(
            formatID: audioOnly ? "audio-\(height)" : "video-\(height)",
            ext: audioOnly ? "m4a" : "mp4",
            width: audioOnly ? nil : height * 16 / 9,
            height: audioOnly ? nil : height,
            fps: audioOnly ? nil : 30,
            videoCodec: audioOnly ? nil : "h264",
            audioCodec: "aac",
            totalBitrate: Double(height),
            audioBitrate: audioOnly ? 128 : nil,
            fileSize: nil,
            fileSizeApprox: 1_000_000,
            formatNote: nil,
            language: nil,
            hasDRM: false,
            trackPresence: MediaTrackPresence(
                video: audioOnly ? .absent : .present,
                audio: .present
            )
        )
    }

    private static func incompleteFormat() -> MediaFormat {
        MediaFormat(
            formatID: "incomplete",
            ext: "mp4",
            width: nil,
            height: nil,
            fps: nil,
            videoCodec: nil,
            audioCodec: nil,
            totalBitrate: nil,
            audioBitrate: nil,
            fileSize: nil,
            fileSizeApprox: nil,
            formatNote: nil,
            language: nil,
            hasDRM: false,
            trackPresence: MediaTrackPresence(video: .present, audio: .unknown)
        )
    }

    private static func makeMetadata(
        url: URL,
        formats: [MediaFormat]
    ) -> MediaMetadata {
        MediaMetadata(
            platform: .youtube,
            title: "cache test",
            author: nil,
            duration: 10,
            thumbnailURL: URL(string: "https://i.ytimg.com/vi/cache/hq.jpg"),
            webpageURL: url,
            extractorKey: "Youtube",
            formats: formats
        )
    }

    private static func itemCount(service: String, account: UUID) -> Int {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        query[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return -1
        }
        return items.count
    }

    private static func aclPaths(service: String, account: UUID) -> [String] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        query[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let ref = result,
              CFGetTypeID(ref) == SecKeychainItemGetTypeID() else {
            return []
        }
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(ref as! SecKeychainItem, &access) == errSecSuccess,
              let access else {
            return []
        }
        var aclList: CFArray?
        guard SecAccessCopyACLList(access, &aclList) == errSecSuccess,
              let acls = aclList as? [SecACL] else {
            return []
        }
        var paths: [String] = []
        for acl in acls {
            var apps: CFArray?
            var description: CFString?
            var prompt: SecKeychainPromptSelector = []
            guard SecACLCopyContents(acl, &apps, &description, &prompt) == errSecSuccess else {
                continue
            }
            for app in (apps as? [SecTrustedApplication] ?? []) {
                var data: CFData?
                guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess,
                      let data else { continue }
                let text = String(decoding: data as Data, as: UTF8.self)
                    .trimmingCharacters(in: .controlCharacters)
                if !text.isEmpty { paths.append(text) }
            }
        }
        return Array(Set(paths)).sorted()
    }

    // MARK: - Test doubles

    private final class ClockBox: @unchecked Sendable {
        var value: TimeInterval
        init(_ value: TimeInterval) { self.value = value }
    }

    private struct StaticMetadataProvider: MediaMetadataProviding {
        let metadata: MediaMetadata
        let context: String

        func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata {
            metadata
        }

        func metadataCacheContext(for platform: MediaPlatform) -> String {
            context
        }
    }

    private final class CountingSecretStore: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [UUID: String] = [:]
        private(set) var saveCount = 0

        func saveToken(_ token: String, for accountID: UUID) throws {
            lock.lock()
            values[accountID] = token
            saveCount += 1
            lock.unlock()
        }

        func readToken(for accountID: UUID) throws -> String? {
            lock.lock()
            defer { lock.unlock() }
            return values[accountID]
        }

        func deleteToken(for accountID: UUID) throws {
            lock.lock()
            values.removeValue(forKey: accountID)
            lock.unlock()
        }
    }

    private final class FakeMediaStore: MediaCookieStoreProtocol, @unchecked Sendable {
        func hasCookies(for platform: MediaPlatform) -> Bool { false }
        func save(cookies: String, for platform: MediaPlatform) throws {}
        func delete(for platform: MediaPlatform) throws {}
    }
}
