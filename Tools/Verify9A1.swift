import AppKit
import Foundation

/// verify-9a1: целевые доработки перед этапом 9B.
/// Сайдбар и действие «Вставить», фильтрация и очистка cookies,
/// фактическая проверка итогового файла, замеры производительности.
@main
struct Verify9A1 {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        print("================================================================")
        print("— Сайдбар: секция «Ссылка» и действие «Вставить»")
        print("================================================================")

        await verifySidebar(check)

        print("================================================================")
        print("— Cookies: изоляция по доменам платформы")
        print("================================================================")

        verifyCookieFiltering(check)

        print("================================================================")
        print("— Cookies: временные файлы и очистка при запуске")
        print("================================================================")

        verifyCookieCleanup(check)

        print("================================================================")
        print("— FFprobe: соответствие итогового файла выбранному формату")
        print("================================================================")

        verifyMediaVerification(check)

        print("================================================================")
        print("— Замеры производительности: монотонность и отсутствие секретов")
        print("================================================================")

        await verifyPerformanceTrace(check)
        await verifyStreamingOutput(check)

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 9A.1 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    // MARK: - Sidebar

    @MainActor
    private static func verifySidebar(_ check: @MainActor (Bool, String) -> Void) async {
        check(SidebarLayout.downloadsSectionTitle == "Downloads", "1. Секция «Загрузки»")
        check(SidebarLayout.linkSectionTitle == "Link", "2. Отдельная секция «Ссылка»")
        check(SidebarLayout.storageSectionTitle == "Storages", "3. Секция «Хранилища»")
        check(SidebarLayout.insertTitle == "Paste", "4. Кнопка переименована в «Вставить»")
        check(SidebarLayout.insertSystemImage == "link", "5. Иконка link сохранена")
        check(SidebarLayout.insertIsNavigationItem == false, "6. «Вставить» — действие, не раздел")

        let destinations: [SidebarDestination] = [
            .activeDownloads, .completedDownloads, .storage(UUID()), .addStorage, .settings
        ]
        check(!destinations.contains(where: { $0.title == SidebarLayout.insertTitle }),
              "7. В сайдбаре нет раздела навигации «Вставить»")
        check(SidebarLayout.torrentTitle == "Torrent…"
                && !SidebarLayout.torrentSystemImage.isEmpty,
              "7a. Рядом с «Вставить» есть действие «Torrent…» с SF Symbol")
        check(SidebarLayout.torrentIsNavigationItem == false,
              "7b. «Torrent…» — действие, не раздел навигации")
        check(!destinations.contains(where: { $0.title == SidebarLayout.torrentTitle }),
              "7c. В сайдбаре нет раздела навигации «Torrent…»")
        check(SidebarDestination.activeDownloads.title == "Active"
                && SidebarDestination.completedDownloads.title == "Completed",
              "8. Состав секции «Загрузки» сохранён")

        // Действие читает буфер, но не меняет текущий раздел.
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("https://www.youtube.com/watch?v=verify9a1", forType: .string)

        let model = AppModel()
        model.selection = .completedDownloads
        model.openLinkSheet(from: pasteboard)
        check(model.showingLinkSheet, "9. «Вставить» открывает окно ссылки")
        check(model.linkSheetSeedText == "https://www.youtube.com/watch?v=verify9a1",
              "10. Ссылка подставлена из буфера обмена")
        check(model.selection == .completedDownloads,
              "11. Текущий выбранный раздел не изменился")
        check(model.showingLinkSheet, "12. Кнопка не создаёт постоянного выбора")

        // Пустой буфер — окно всё равно открывается для ручного ввода.
        model.showingLinkSheet = false
        pasteboard.clearContents()
        model.openLinkSheet(from: pasteboard)
        check(model.showingLinkSheet && model.linkSheetSeedText == nil,
              "13. Пустой буфер: окно открыто, поле пустое")

        // Повторное нажатие всегда перечитывает буфер.
        pasteboard.clearContents()
        pasteboard.setString("https://vimeo.com/123456", forType: .string)
        model.openLinkSheet(from: pasteboard)
        check(model.linkSheetSeedText == "https://vimeo.com/123456",
              "14. Повторное нажатие перечитывает буфер")
    }

    // MARK: - Cookies: filter

    private static let mixedCookies = """
    # Netscape HTTP Cookie File
    # Exported by test browser from /Users/secret/cookies.txt
    .youtube.com\tTRUE\t/\tTRUE\t0\tSID\tyoutube-session
    #HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t0\tHSID\thttponly-session
    .google.com\tTRUE\t/\tTRUE\t0\tSID\tgoogle-mail-session
    evil-youtube.com\tTRUE\t/\tTRUE\t0\tSID\tunsafe-suffix
    notyoutube.com\tTRUE\t/\tTRUE\t0\tSID\tunsafe-suffix-2
    youtube.com.evil.com\tTRUE\t/\tTRUE\t0\tSID\tunsafe-suffix-3
    www.youtube.com\tFALSE\t/\tFALSE\t0\tPREF\thost-only-pref

    """

    @MainActor
    private static func verifyCookieFiltering(_ check: @MainActor (Bool, String) -> Void) {
        let filtered = try? MediaCookieStore.filter(mixedCookies, for: .youtube)
        guard let filtered else {
            check(false, "15. Фильтрация cookies по домену YouTube")
            return
        }

        check(filtered.accepted == 3, "15. Приняты cookies только youtube.com")
        check(filtered.rejected == 4, "15a. Посторонние домены отброшены")
        check(filtered.text.contains("youtube-session"), "16. Cookie основного домена сохранена")
        check(filtered.text.contains("#HttpOnly_.youtube.com")
                && filtered.text.contains("httponly-session"),
              "16a. HttpOnly-запись сохранена с префиксом")
        check(filtered.text.contains("PREF\thost-only-pref"),
              "16b. Host-only cookie (FALSE во втором поле) сохранена")
        check(!filtered.text.contains("google-mail-session"),
              "17. Cookies Google почты не передаются")
        check(!filtered.text.contains("unsafe-suffix"),
              "17a. Суффикс без границы точки не совпадает")
        check(!filtered.text.contains("/Users/secret"),
              "17b. Комментарии экспортёра с путём не сохраняются")
        check(filtered.text.hasPrefix("# Netscape HTTP Cookie File\n"),
              "17c. Заголовок Netscape сформирован заново")

        // Пустой результат — понятная ошибка импорта.
        let unrelated = "# Netscape HTTP Cookie File\n.facebook.com\tTRUE\t/\tTRUE\t0\tC_USER\tx\n"
        do {
            _ = try MediaCookieStore.filter(unrelated, for: .youtube)
            check(false, "18. Импорт без cookies платформы отклоняется")
        } catch {
            check(error.localizedDescription.contains("youtube.com"),
                  "18. Импорт без cookies платформы отклоняется")
        }

        // Домен платформы не должен утекать в другую платформу.
        let cross = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tx\n"
        do {
            _ = try MediaCookieStore.filter(cross, for: .tiktok)
            check(false, "19. Cookies YouTube не принимаются как TikTok")
        } catch {
            check(true, "19. Cookies YouTube не принимаются как TikTok")
        }

        // Реальное хранилище сохраняет уже отфильтрованный текст.
        let suite = "verify9a1-cookies-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)
        let secret = FakeSecretStore()
        let store = MediaCookieStore(store: secret, defaults: defaults)
        do {
            try store.save(cookies: mixedCookies, for: .youtube)
            let stored = secret.value(for: MediaCookieStore.accountID(for: .youtube)) ?? ""
            check(stored.contains("youtube-session")
                    && !stored.contains("google-mail-session")
                    && !stored.contains("unsafe-suffix"),
                  "20. В Keychain попадает только отфильтрованный набор")
            check(store.hasCookies(for: .youtube), "20a. Флаг cookies установлен")
            check(!store.hasCookies(for: .tiktok), "20b. Другая платформа не получает cookies")
            let readBack = try store.cookies(for: .youtube) ?? ""
            check(readBack.contains("youtube-session")
                    && !readBack.contains("google-mail-session"),
                  "20c. Чтение также фильтрует набор")

            // Старая запись 9A могла содержать все cookies: фильтрация
            // должна сработать и при чтении, без перезаписи Keychain.
            secret.setValue(mixedCookies, for: MediaCookieStore.accountID(for: .youtube))
            let legacyRead = try store.cookies(for: .youtube) ?? ""
            check(legacyRead.contains("youtube-session")
                    && !legacyRead.contains("google-mail-session"),
                  "21. Старая нефильтрованная запись очищается при чтении")

            try store.delete(for: .youtube)
            check(secret.value(for: MediaCookieStore.accountID(for: .youtube)) == nil,
                  "22. Удаление cookies")
        } catch {
            check(false, "20. Ошибка хранилища cookies: \(error.localizedDescription)")
        }
        defaults?.removePersistentDomain(forName: suite)
    }

    // MARK: - Cookies: cleanup

    @MainActor
    private static func verifyCookieCleanup(_ check: @MainActor (Bool, String) -> Void) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify9a1-cleanup-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("media", isDirectory: true)
        let manager = FileManager.default
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }

        let deadPID: pid_t = 999_999
        let liveHelperPID: pid_t = 1
        let ownPID = getpid()

        let deadDir = root.appendingPathComponent("dead", isDirectory: true)
        let liveDir = root.appendingPathComponent("live", isDirectory: true)
        let ownDir = root.appendingPathComponent("own", isDirectory: true)
        let legacyOldDir = root.appendingPathComponent("legacy-old", isDirectory: true)
        let legacyFreshDir = root.appendingPathComponent("legacy-fresh", isDirectory: true)
        let activeDir = root.appendingPathComponent("active", isDirectory: true)
        for dir in [deadDir, liveDir, ownDir, legacyOldDir, legacyFreshDir, activeDir] {
            try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        func write(_ dir: URL, _ name: String, age: TimeInterval = 0) -> URL {
            let url = dir.appendingPathComponent(name)
            try? Data("cookie".utf8).write(to: url)
            if age > 0 {
                try? manager.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-age)],
                    ofItemAtPath: url.path
                )
            }
            return url
        }

        let dead = write(deadDir, "cookies-\(deadPID)-\(UUID().uuidString).txt")
        let deadPart = write(deadDir, "source.mp4.part")
        let deadMedia = write(deadDir, "source.mp4")
        let deadLookalike = write(deadDir, "cookies-not-a-uuid.txt")
        let live = write(liveDir, "cookies-\(liveHelperPID)-\(UUID().uuidString).txt")
        let own = write(ownDir, "cookies-\(ownPID)-\(UUID().uuidString).txt")
        let legacyOld = write(
            legacyOldDir,
            "cookies-\(UUID().uuidString).txt",
            age: MediaCookieStore.legacyCookieAge + 60
        )
        let legacyFresh = write(legacyFreshDir, "cookies-\(UUID().uuidString).txt")
        let active = write(activeDir, "cookies-\(deadPID)-\(UUID().uuidString).txt")
        let userFile = base.appendingPathComponent("user-cookies.txt")
        try? Data("user".utf8).write(to: userFile)

        let livePIDChecker: (pid_t) -> Bool = { $0 == liveHelperPID || $0 == ownPID }
        let executable: (pid_t) -> String? = { pid in
            pid == liveHelperPID ? "yt-dlp" : "Finder"
        }

        MediaWorkingDirectoryRegistry.activate(activeDir)
        MediaCookieStore.cleanupStaleTemporaryFiles(
            root: root,
            now: Date(),
            isProcessRunning: livePIDChecker,
            executableName: executable
        )

        check(!manager.fileExists(atPath: dead.path), "23. Cookies мёртвого процесса удалены")
        check(manager.fileExists(atPath: deadPart.path), "23a. Частичная загрузка сохранена")
        check(manager.fileExists(atPath: deadMedia.path), "23b. Готовый медиафайл сохранён")
        check(manager.fileExists(atPath: deadLookalike.path), "23c. Посторонний файл не удалён")
        check(manager.fileExists(atPath: live.path), "24. Cookies живого yt-dlp сохранены")
        check(manager.fileExists(atPath: own.path), "24a. Cookies текущего процесса сохранены")
        check(!manager.fileExists(atPath: legacyOld.path), "25. Старый файл 9A удалён после порога")
        check(manager.fileExists(atPath: legacyFresh.path), "25a. Свежий файл 9A не удалён")
        check(manager.fileExists(atPath: active.path), "26. Каталог активной загрузки не очищается")
        check(manager.fileExists(atPath: userFile.path), "26a. Пользовательский cookies-файл не тронут")
        check(MediaCookieStore.cookieFileProcessID("cookies-not-a-uuid.txt") == nil,
              "26b. Очистка не распознаёт посторонние имена")

        MediaWorkingDirectoryRegistry.deactivate(activeDir)
        MediaCookieStore.cleanupStaleTemporaryFiles(
            root: root,
            now: Date(),
            isProcessRunning: livePIDChecker,
            executableName: executable
        )
        check(!manager.fileExists(atPath: active.path),
              "27. После завершения процесса cookies активного каталога удаляются")

        // Временный файл создаётся с PID в имени и правами 0600.
        let tempDir = base.appendingPathComponent("temp", isDirectory: true)
        try? manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let temp = try? MediaCookieStore.writeTemporaryFile(cookies: "x", in: tempDir)
        if let temp {
            let name = temp.lastPathComponent
            check(MediaCookieStore.cookieFileProcessID(name) == ownPID,
                  "28. Имя временного cookies-файла содержит PID")
            let attrs = try? manager.attributesOfItem(atPath: temp.path)
            check((attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                  "28a. Временный файл 0600")
        } else {
            check(false, "28. Временный cookies-файл не создан")
        }
    }

    // MARK: - FFprobe verification

    @MainActor
    private static func verifyMediaVerification(_ check: @MainActor (Bool, String) -> Void) {
        let landscapeVideo = format(
            id: "137", ext: "mp4", width: 1920, height: 1080, video: "h264"
        )
        let portraitVideo = format(
            id: "299", ext: "mp4", width: 1080, height: 1920, video: "h264"
        )
        let aac = format(id: "140", ext: "m4a", audio: "aac", abr: 128)
        let mp3 = format(id: "140", ext: "webm", audio: "opus", abr: 160)

        let landscapeSelection = selection(
            video: landscapeVideo,
            audio: aac,
            container: .mp4,
            expectedExt: "mp4"
        )
        let portraitSelection = selection(
            video: portraitVideo,
            audio: aac,
            container: .mp4,
            expectedExt: "mp4"
        )

        func probe(
            _ streams: [ProbedMediaStream],
            formatName: String = "mov,mp4,m4a,3gp,3g2,mj2"
        ) -> ProbedMedia {
            ProbedMedia(streams: streams, formatName: formatName)
        }

        func stream(
            _ type: String,
            _ codec: String?,
            width: Int? = nil,
            height: Int? = nil,
            rotation: Int = 0,
            attached: Bool = false
        ) -> ProbedMediaStream {
            ProbedMediaStream(
                type: type,
                codec: codec,
                width: width,
                height: height,
                rotation: rotation,
                isAttachedPicture: attached
            )
        }

        var videoOptions = MediaDownloadOptions()
        videoOptions.mode = .video

        check((try? MediaFileVerifier.verify(
            probe([stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")]),
            options: videoOptions,
            selection: landscapeSelection,
            actualExtension: "mp4"
        )) != nil, "29. Корректное видео 1920×1080 принято")

        check((try? MediaFileVerifier.verify(
            probe([stream("video", "h264", width: 1920, height: 1080, rotation: 90), stream("audio", "aac")]),
            options: videoOptions,
            selection: portraitSelection,
            actualExtension: "mp4"
        )) != nil, "30. Вертикальное видео 1920×1080 + rotation 90 = 1080p")

        check((try? MediaFileVerifier.verify(
            probe([stream("video", "h264", width: 1920, height: 1080, rotation: 270), stream("audio", "aac")]),
            options: videoOptions,
            selection: portraitSelection,
            actualExtension: "mp4"
        )) != nil, "30a. Rotation 270 также переставляет стороны")

        do {
            try MediaFileVerifier.verify(
                probe([stream("video", "h264", width: 1280, height: 720), stream("audio", "aac")]),
                options: videoOptions,
                selection: landscapeSelection,
                actualExtension: "mp4"
            )
            check(false, "31. Неверное разрешение отклоняется")
        } catch {
            check(error.localizedDescription.lowercased().contains("resolution"),
                  "31. Неверное разрешение отклоняется")
        }

        do {
            try MediaFileVerifier.verify(
                probe([stream("video", "h264", width: 1080, height: 1920), stream("audio", "aac")]),
                options: videoOptions,
                selection: landscapeSelection,
                actualExtension: "mp4"
            )
            check(false, "31a. Перепутанная ориентация отклоняется")
        } catch {
            check(true, "31a. Перепутанная ориентация отклоняется")
        }

        do {
            try MediaFileVerifier.verify(
                probe([stream("video", "h264", width: 1920, height: 1080)]),
                options: videoOptions,
                selection: landscapeSelection,
                actualExtension: "mp4"
            )
            check(false, "32. Отсутствие аудио при выбранной дорожке отклоняется")
        } catch {
            check(error.localizedDescription.lowercased().contains("audio stream"),
                  "32. Отсутствие аудио при выбранной дорожке отклоняется")
        }

        do {
            try MediaFileVerifier.verify(
                probe(
                    [stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")],
                    formatName: "matroska,webm"
                ),
                options: videoOptions,
                selection: landscapeSelection,
                actualExtension: "mkv"
            )
            check(false, "33. Неверный контейнер отклоняется")
        } catch {
            check(error.localizedDescription.lowercased().contains("container"),
                  "33. Неверный контейнер отклоняется")
        }

        do {
            try MediaFileVerifier.verify(
                probe([stream("video", "hevc", width: 1920, height: 1080), stream("audio", "aac")]),
                options: videoOptions,
                selection: landscapeSelection,
                actualExtension: "mp4"
            )
            check(false, "34. Неверный видеокодек отклоняется")
        } catch {
            check(error.localizedDescription.lowercased().contains("codec"),
                  "34. Неверный видеокодек отклоняется")
        }

        // Аудио: MP3, M4A, original, обложка.
        var audioOptions = MediaDownloadOptions()
        audioOptions.mode = .audio
        audioOptions.audioFormat = .mp3
        let mp3Selection = selection(
            video: nil,
            audio: mp3,
            container: nil,
            expectedExt: "mp3"
        )
        check((try? MediaFileVerifier.verify(
            probe([stream("audio", "mp3")], formatName: "mp3"),
            options: audioOptions,
            selection: mp3Selection,
            actualExtension: "mp3"
        )) != nil, "35. MP3-аудио принято")

        check((try? MediaFileVerifier.verify(
            probe(
                [stream("audio", "mp3"), stream("video", "mjpeg", attached: true)],
                formatName: "mp3"
            ),
            options: audioOptions,
            selection: mp3Selection,
            actualExtension: "mp3"
        )) != nil, "35a. Встроенная обложка допустима")

        do {
            try MediaFileVerifier.verify(
                probe([stream("audio", "mp3"), stream("video", "h264", width: 1920, height: 1080)], formatName: "mp3"),
                options: audioOptions,
                selection: mp3Selection,
                actualExtension: "mp3"
            )
            check(false, "35b. Реальная видеодорожка в аудио отклоняется")
        } catch {
            check(error.localizedDescription.lowercased().contains("video stream"),
                  "35b. Реальная видеодорожка в аудио отклоняется")
        }

        do {
            try MediaFileVerifier.verify(
                probe([stream("audio", "aac")], formatName: "mp3"),
                options: audioOptions,
                selection: mp3Selection,
                actualExtension: "mp3"
            )
            check(false, "35c. Подмена кодека MP3 отклоняется")
        } catch {
            check(true, "35c. Подмена кодека MP3 отклоняется")
        }

        audioOptions.audioFormat = .m4a
        let m4aSelection = selection(video: nil, audio: aac, container: nil, expectedExt: "m4a")
        check((try? MediaFileVerifier.verify(
            probe([stream("audio", "aac")], formatName: "mov,mp4,m4a,3gp,3g2,mj2"),
            options: audioOptions,
            selection: m4aSelection,
            actualExtension: "m4a"
        )) != nil, "36. M4A/AAC принят")

        do {
            try MediaFileVerifier.verify(
                probe([stream("audio", "mp3")], formatName: "mp3"),
                options: audioOptions,
                selection: m4aSelection,
                actualExtension: "m4a"
            )
            check(false, "36a. MP3 вместо M4A отклоняется")
        } catch {
            check(true, "36a. MP3 вместо M4A отклоняется")
        }

        audioOptions.audioFormat = .original
        let originalSelection = selection(video: nil, audio: aac, container: nil, expectedExt: "m4a")
        check((try? MediaFileVerifier.verify(
            probe([stream("audio", "aac")], formatName: "mov,mp4,m4a,3gp,3g2,mj2"),
            options: audioOptions,
            selection: originalSelection,
            actualExtension: "m4a"
        )) != nil, "37. Original AAC сохраняется без перекодирования")

        // Разбор ответа FFprobe с rotation и attached_pic.
        let json = """
        {"streams":[
          {"codec_type":"video","codec_name":"h264","width":1920,"height":1080,
           "side_data_list":[{"rotation":90}],"disposition":{"attached_pic":0}},
          {"codec_type":"audio","codec_name":"aac"}
        ],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"19.0"}}
        """
        let parsed = try? MediaFileVerifier.parse(Data(json.utf8))
        check(parsed?.streams.first?.rotation == 90, "38. FFprobe rotation разобран")
        check(parsed?.streams.first?.isAttachedPicture == false, "38a. attached_pic разобран")
        check(parsed?.formatName.contains("mp4") == true, "38b. Контейнер разобран")
        check(parsed?.duration == 19.0, "38d. FFprobe format.duration parsed")

        let numericDurationJSON = """
        {"streams":[{"codec_type":"audio","codec_name":"aac"}],"format":{"format_name":"m4a","duration":298.5}}
        """
        let numericParsed = try? MediaFileVerifier.parse(Data(numericDurationJSON.utf8))
        check(numericParsed?.duration == 298.5, "38e. Numeric format.duration parsed")

        let naDurationJSON = """
        {"streams":[{"codec_type":"audio","codec_name":"aac"}],"format":{"format_name":"m4a","duration":"N/A"}}
        """
        let naParsed = try? MediaFileVerifier.parse(Data(naDurationJSON.utf8))
        check(naParsed != nil && naParsed?.duration == nil, "38f. Non-numeric N/A duration parses as nil")

        let truncatedProbe = ProbedMedia(
            streams: [stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2",
            duration: 12.0
        )
        check((try? MediaFileVerifier.verify(
            truncatedProbe,
            options: videoOptions,
            selection: landscapeSelection,
            actualExtension: "mp4",
            expectedDuration: 300.0
        )) == nil, "38g. Truncated VOD video (12s vs 300s) rejected")

        let validDurationProbe = ProbedMedia(
            streams: [stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2",
            duration: 298.0
        )
        check((try? MediaFileVerifier.verify(
            validDurationProbe,
            options: videoOptions,
            selection: landscapeSelection,
            actualExtension: "mp4",
            expectedDuration: 300.0
        )) != nil, "38h. Valid VOD duration (298s vs 300s) accepted")

        let zeroDurationProbe = ProbedMedia(
            streams: [stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2",
            duration: 0.0
        )
        check((try? MediaFileVerifier.verify(
            zeroDurationProbe,
            options: videoOptions,
            selection: landscapeSelection,
            actualExtension: "mp4",
            expectedDuration: nil
        )) == nil, "38i. Zero-second empty container rejected even without expectedDuration")

        let missingDurationProbe = ProbedMedia(
            streams: [stream("video", "h264", width: 1920, height: 1080), stream("audio", "aac")],
            formatName: "mov,mp4,m4a,3gp,3g2,mj2",
            duration: nil
        )
        check((try? MediaFileVerifier.verify(
            missingDurationProbe,
            options: videoOptions,
            selection: landscapeSelection,
            actualExtension: "mp4",
            expectedDuration: 300.0
        )) == nil, "38j. Missing duration rejected when VOD expectedDuration >= 15s")

        let truncatedAudioProbe = ProbedMedia(
            streams: [stream("audio", "mp3")],
            formatName: "mp3",
            duration: 12.0
        )
        audioOptions.audioFormat = .mp3
        check((try? MediaFileVerifier.verify(
            truncatedAudioProbe,
            options: audioOptions,
            selection: mp3Selection,
            actualExtension: "mp3",
            expectedDuration: 300.0
        )) == nil, "38k. Truncated VOD audio (12s vs 300s) rejected")

        let validAudioProbe = ProbedMedia(
            streams: [stream("audio", "mp3")],
            formatName: "mp3",
            duration: 298.0
        )
        check((try? MediaFileVerifier.verify(
            validAudioProbe,
            options: audioOptions,
            selection: mp3Selection,
            actualExtension: "mp3",
            expectedDuration: 300.0
        )) != nil, "38l. Valid VOD audio duration (298s vs 300s) accepted")

        let coverJSON = """
        {"streams":[
          {"codec_type":"audio","codec_name":"mp3"},
          {"codec_type":"video","codec_name":"mjpeg","disposition":{"attached_pic":1}}
        ],"format":{"format_name":"mp3"}}
        """
        let cover = try? MediaFileVerifier.parse(Data(coverJSON.utf8))
        check(cover?.streams.last?.isAttachedPicture == true, "38c. Обложка помечена FFprobe")

        check(MediaFileVerifier.displayDimensions(width: 1920, height: 1080, rotation: 0)
                == (1920, 1080), "39. Без поворота стороны не меняются")
        check(MediaFileVerifier.displayDimensions(width: 1920, height: 1080, rotation: 90)
                == (1080, 1920), "39a. Поворот 90 переставляет стороны")
    }

    // MARK: - Performance trace

    @MainActor
    private static func verifyPerformanceTrace(_ check: @MainActor (Bool, String) -> Void) async {
        let trace = MediaPerformanceTrace(name: "verify-performance")
        let start = trace.checkpoint()
        try? await Task.sleep(for: .milliseconds(25))
        trace.record("metadata.total", since: start)
        let samples = trace.snapshot()
        check(samples.count == 1, "40. Замер этапа записан")
        check((samples.first?.milliseconds ?? 0) >= 10,
              "40a. Используются монотонные часы (≥ 10 мс)")
        check(samples.allSatisfy { $0.milliseconds >= 0 }, "40b. Отрицательных длительностей нет")

        trace.record("https://example.com/watch?token=SECRET&cookie=abc", milliseconds: 1.5)
        trace.record("download.firstProgress", since: start)
        let summary = trace.summaryLine()
        check(!summary.contains("example.com") && !summary.contains("SECRET")
                && !summary.contains("token") && !summary.contains("cookie"),
              "41. В диагностике нет URL, токенов и cookies")
        check(summary.contains("download.firstProgress="),
              "41a. Безопасное имя этапа сохранено")
        check(!summary.contains("://"), "41b. Схема URL не попадает в строку")
        check(trace.snapshot().count == 3, "41c. Небезопасное имя не теряет замер")
    }

    /// Регрессия: read(upToCount:) на pipe отдавал вывод только в конце.
    /// Прогресс yt-dlp должен приходить по мере появления строк.
    @MainActor
    private static func verifyStreamingOutput(_ check: @MainActor (Bool, String) -> Void) async {
        let start = DispatchTime.now().uptimeNanoseconds
        let box = FirstOutputBox()
        _ = try? await ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo first; sleep 0.7; echo second"],
            timeout: 10,
            environment: ["PATH": "/usr/bin:/bin"],
            onOutput: { _, data in
                let text = String(decoding: data, as: UTF8.self)
                if text.contains("first") {
                    box.markIfNeeded(
                        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    )
                }
            }
        )
        let end = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let first = box.value
        check(first != nil, "42. Вывод процесса приходит потоком")
        check(first.map { end - $0 > 300 } == true,
              "42a. Первая строка приходит до завершения процесса")

        // Живое чтение не должно резать многобайтовый UTF-8 на границе chunk.
        let line = "DD_FILE {\"filepath\":\"/tmp/видео.mp4\",\"title\":\"Привет\"}\n"
        let bytes = Data(line.utf8)
        let marker = Data("Привет".utf8)
        let markerRange = bytes.range(of: marker)
        let splitIndex = (markerRange?.lowerBound ?? 0) + 1
        let accumulator = DataLineAccumulator()
        let before = accumulator.consume(bytes.prefix(splitIndex))
        let after = accumulator.consume(bytes.suffix(from: splitIndex))
        check(before.isEmpty && after.count == 1,
              "43. Разрезанный UTF-8 не создаёт ложных строк")
        check(after.first?.contains("Привет") == true
                && after.first?.contains("видео.mp4") == true,
              "43a. JSON с кириллицей собран без повреждений")
        check(accumulator.flush().isEmpty, "43b. Буфер пуст после перевода строки")
    }

    // MARK: - Fixtures

    private static func format(
        id: String,
        ext: String,
        width: Int? = nil,
        height: Int? = nil,
        video: String? = nil,
        audio: String? = nil,
        abr: Double? = nil
    ) -> MediaFormat {
        MediaFormat(
            formatID: id,
            ext: ext,
            width: width,
            height: height,
            fps: 30,
            videoCodec: video,
            audioCodec: audio,
            totalBitrate: nil,
            audioBitrate: abr,
            fileSize: nil,
            fileSizeApprox: nil,
            formatNote: nil,
            language: nil,
            hasDRM: false
        )
    }

    private static func selection(
        video: MediaFormat?,
        audio: MediaFormat?,
        container: MediaContainer?,
        expectedExt: String
    ) -> MediaFormatSelection {
        MediaFormatSelection(
            videoFormat: video,
            audioFormat: audio,
            outputContainer: container,
            expectedExtension: expectedExt,
            formatExpression: [video?.formatID, audio?.formatID]
                .compactMap { $0 }
                .joined(separator: "+"),
            estimatedSize: nil,
            sizeIsApproximate: true,
            requiresRemux: false,
            requiresAudioConversion: false,
            warnings: []
        )
    }
}

private final class FirstOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?

    var value: Double? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func markIfNeeded(_ milliseconds: Double) {
        lock.lock()
        if stored == nil { stored = milliseconds }
        lock.unlock()
    }
}

private final class FakeSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]

    func saveToken(_ token: String, for accountID: UUID) throws {
        lock.lock()
        values[accountID] = token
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

    func value(for accountID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[accountID]
    }

    func setValue(_ value: String, for accountID: UUID) {
        lock.lock()
        values[accountID] = value
        lock.unlock()
    }
}
