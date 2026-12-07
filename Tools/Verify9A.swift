import CryptoKit
import Darwin
import Foundation

/// verify-9a: встроенные медиакомпоненты, метаданные, выбор форматов,
/// прогресс/постобработка, безопасность аргументов, UI-модель и
/// первоначальная загрузка нового облачного аккаунта.
@main
struct Verify9A {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        await verifyCollections(check)
        if CommandLine.arguments.contains("--collections") {
            exit(failures == 0 ? 0 : 1)
        }

        print("================================================================")
        print("— Встроенные компоненты")
        print("================================================================")

        await verifyComponents(check)
        verifyYTDLPReleaseSignature(check)

        print("================================================================")
        print("— Метаданные (фикстуры, без сети)")
        print("================================================================")

        let fixtures = verifyMetadata(check)

        print("================================================================")
        print("— Выбор форматов и качества")
        print("================================================================")

        verifyFormatSelection(check, fixtures: fixtures)
        await verifyMediaExport(check)

        print("================================================================")
        print("— Прогресс, постобработка и итоговый файл")
        print("================================================================")

        verifyProgress(check)
        verifyFileHandling(check)
        await verifyCancellation(check)
        await verifyResumeIntegrityAndCleanup(check, fixtures: fixtures)

        print("================================================================")
        print("— Безопасность аргументов и URL")
        print("================================================================")

        verifySecurity(check, fixtures: fixtures)
        await verifyMediaProxy(check)

        print("================================================================")
        print("— UI-модель «Ссылка» (видео/аудио, без скачивания)")
        print("================================================================")

        await verifyViewModel(check, fixtures: fixtures)

        print("================================================================")
        print("— История заданий")
        print("================================================================")

        verifyHistory(check, fixtures: fixtures)

        print("================================================================")
        print("— Новое облачное хранилище: содержимое без ручного обновления")
        print("================================================================")

        await verifyCloudInitialLoad(check)

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 9A ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    // MARK: - Fixtures

    private struct Fixtures {
        let landscape: MediaMetadata
        let vertical: MediaMetadata
        let uhd: MediaMetadata
        let combined: MediaMetadata
        let webmOnly: MediaMetadata
        let h264Only: MediaMetadata
        let noSize: MediaMetadata
        let opusOnly: MediaMetadata
    }

    private static func format(
        _ id: String,
        ext: String,
        width: Int? = nil,
        height: Int? = nil,
        video: String? = nil,
        audio: String? = nil,
        tbr: Double? = nil,
        abr: Double? = nil,
        fps: Double? = nil,
        size: Int64? = nil,
        approx: Int64? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "format_id": id,
            "ext": ext,
            "vcodec": video ?? "none",
            "acodec": audio ?? "none"
        ]
        if let width { dict["width"] = width }
        if let height { dict["height"] = height }
        if let tbr { dict["tbr"] = tbr }
        if let abr { dict["abr"] = abr }
        if let fps { dict["fps"] = fps }
        if let size { dict["filesize"] = size }
        if let approx { dict["filesize_approx"] = approx }
        return dict
    }

    private static func makeJSON(
        title: String,
        formats: [[String: Any]],
        duration: Double? = 60,
        extractor: String = "Youtube",
        url: String = "https://www.youtube.com/watch?v=test123",
        extra: [String: Any] = [:]
    ) -> Data {
        var root: [String: Any] = [
            "id": "test123",
            "_type": "video",
            "title": title,
            "formats": formats,
            "extractor_key": extractor,
            "webpage_url": url,
            "thumbnail": "https://i.ytimg.com/vi/test123/hqdefault.jpg"
        ]
        if let duration { root["duration"] = duration }
        for (key, value) in extra { root[key] = value }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private static func httpURL(_ string: String) -> URL {
        URL(string: string)!
    }

    @MainActor
    private static func verifyMetadata(_ check: @MainActor (Bool, String) -> Void) -> Fixtures {
        let url = httpURL("https://www.youtube.com/watch?v=test123")

        let landscapeData = makeJSON(
            title: "Обычное видео",
            formats: [
                format("137", ext: "mp4", width: 1920, height: 1080, video: "avc1.640028", tbr: 4500, fps: 30, size: 100_000_000),
                format("140", ext: "m4a", audio: "mp4a.40.2", abr: 128, size: 10_000_000),
                format("22", ext: "mp4", width: 1280, height: 720, video: "avc1.64001F", audio: "mp4a.40.2", tbr: 2000, size: 50_000_000)
            ]
        )
        let verticalData = makeJSON(
            title: "Вертикальное видео",
            formats: [
                format("v1080", ext: "mp4", width: 1080, height: 1920, video: "avc1.640028", fps: 60, size: 80_000_000),
                format("a140", ext: "m4a", audio: "mp4a.40.2", abr: 128, size: 8_000_000)
            ]
        )
        let uhdData = makeJSON(
            title: "4K видео",
            formats: [
                format("315", ext: "webm", width: 3840, height: 2160, video: "vp09.00.50.08", fps: 60, size: 900_000_000),
                format("251", ext: "webm", audio: "opus", abr: 160, size: 12_000_000),
                format("137", ext: "mp4", width: 1920, height: 1080, video: "avc1", size: 200_000_000)
            ]
        )
        let combinedData = makeJSON(
            title: "Совмещённый поток",
            formats: [
                format("18", ext: "mp4", width: 640, height: 360, video: "avc1.42001E", audio: "mp4a.40.2", size: 12_000_000)
            ]
        )
        let webmOnlyData = makeJSON(
            title: "Только WebM",
            formats: [
                format("vp8", ext: "webm", width: 640, height: 360, video: "vp08.00.10.08", size: 10_000_000),
                format("vorb", ext: "webm", audio: "vorbis", abr: 128, size: 1_000_000)
            ]
        )
        let h264OnlyData = makeJSON(
            title: "Только H.264",
            formats: [
                format("h264", ext: "mp4", width: 1280, height: 720, video: "avc1", size: 20_000_000),
                format("aac", ext: "m4a", audio: "mp4a.40.2", abr: 128, size: 2_000_000)
            ]
        )
        let noSizeData = makeJSON(
            title: "Без точного размера",
            formats: [
                format("137", ext: "mp4", width: 1920, height: 1080, video: "avc1", approx: 123_000_000),
                format("140", ext: "m4a", audio: "mp4a.40.2", abr: 128)
            ]
        )
        let opusOnlyData = makeJSON(
            title: "Только Opus",
            formats: [
                format("251", ext: "webm", audio: "opus", abr: 160, size: 5_000_000),
                format("137", ext: "mp4", width: 1920, height: 1080, video: "avc1", size: 50_000_000)
            ]
        )

        func parse(_ data: Data, _ label: String) -> MediaMetadata? {
            do {
                return try MediaMetadataParser.parse(data: data, requestedURL: url, platform: .youtube)
            } catch {
                check(false, "\(label): \(error)")
                return nil
            }
        }

        let landscape = parse(landscapeData, "обычное видео")
        if let landscape {
            check(landscape.title == "Обычное видео", "1. Название разобрано")
            check(landscape.author == nil, "2. Отсутствующий автор не выдумывается")
            check(landscape.duration == 60, "3. Длительность разобрана")
            check(landscape.platform == .youtube, "4. Платформа определена")
            check(landscape.videoFormats.count == 2, "5. Видеопотоки разобраны")
            check(landscape.audioOnlyFormats.count == 1, "6. Отдельный аудиопоток разобран")
            check(landscape.thumbnailURL?.scheme == "https", "7. Обложка только HTTPS")
        } else {
            check(false, "обычное видео не разобрано")
        }

        let vertical = parse(verticalData, "вертикальное видео")
        if let vertical {
            check(vertical.maxEffectiveHeight == 1080,
                  "8. Вертикальное 1080×1920 определяется как 1080p")
            check(vertical.videoFormats.first?.isPortrait == true, "9. Portrait-признак")
        } else {
            check(false, "вертикальное видео не разобрано")
        }

        let uhd = parse(uhdData, "4K")
        if let uhd {
            check(uhd.maxEffectiveHeight == 2160, "10. 4K не ограничивается 1080p")
        } else {
            check(false, "4K не разобрано")
        }

        let combined = parse(combinedData, "совмещённый")
        if let combined {
            check(combined.videoFormats.first?.hasAudio == true, "11. Совмещённый поток распознан")
        } else {
            check(false, "совмещённый поток не разобран")
        }

        let webmOnly = parse(webmOnlyData, "WebM")
        let h264Only = parse(h264OnlyData, "H.264")
        let noSize = parse(noSizeData, "без размера")
        if let noSize {
            let options = MediaDownloadOptions()
            if let selection = try? MediaFormatSelector.select(metadata: noSize, options: options) {
                check(selection.sizeIsApproximate, "12. Неточный размер помечается приблизительным")
                check((selection.estimatedSize ?? 0) > 0, "13. Приблизительный размер показан")
            } else {
                check(false, "выбор без точного размера")
            }
        } else {
            check(false, "видео без размера не разобрано")
        }

        let opusOnly = parse(opusOnlyData, "Opus")

        // Ошибки форматов/доступности.
        do {
            _ = try MediaMetadataParser.parse(
                data: Data("{not json".utf8),
                requestedURL: url,
                platform: .youtube
            )
            check(false, "14. Повреждённый JSON должен отклоняться")
        } catch let error as MediaError {
            check(error == .metadataInvalid, "14. Повреждённый JSON → metadataInvalid")
        } catch {
            check(false, "14. Неожиданная ошибка JSON")
        }

        do {
            let playlist = makeJSON(
                title: "Плейлист",
                formats: [],
                extra: ["_type": "playlist", "entries": [[:], [:]]]
            )
            _ = try MediaMetadataParser.parse(data: playlist, requestedURL: url, platform: .youtube)
            check(false, "15. Плейлист должен отклоняться")
        } catch let error as MediaError {
            check(error == .collectionNeedsSelection, "15. Для отдельной загрузки плейлиста требуется выбор элементов")
        } catch {
            check(false, "15. Неожиданная ошибка плейлиста")
        }

        do {
            let photo = makeJSON(
                title: "Фото",
                formats: [format("img", ext: "jpg")]
            )
            _ = try MediaMetadataParser.parse(data: photo, requestedURL: url, platform: .instagram)
            check(false, "16. Фото без видео должно отклоняться")
        } catch let error as MediaError {
            check(error == .noMedia, "16. Фото без видео → noMedia")
        } catch {
            check(false, "16. Неожиданная ошибка фото")
        }

        do {
            var format = format("live", ext: "mp4", video: "h264", audio: "aac")
            format["protocol"] = "m3u8_native"
            let live = makeJSON(title: "Live", formats: [format], extra: ["is_live": true])
            let metadata = try MediaMetadataParser.parse(data: live, requestedURL: url, platform: .youtube)
            check(metadata.isLive && metadata.formats.first?.isHLS == true, "17. Активный HLS-эфир доступен для записи")
            let cache = MediaMetadataCache()
            cache.store(metadata, url: url, platform: .youtube, authContext: "test")
            check(cache.count == 0, "17a. Состояние эфира повторно проверяется перед началом записи")
            let upcoming = makeJSON(title: "Upcoming", formats: [], extra: ["live_status": "is_upcoming"])
            _ = try MediaMetadataParser.parse(data: upcoming, requestedURL: url, platform: .youtube)
            check(false, "17b. Будущий эфир нельзя записывать до начала")
        } catch let error as MediaError {
            check(error == .liveUpcoming, "17b. Будущий эфир → понятная ошибка")
        } catch {
            check(false, "17. Неожиданная ошибка live")
        }

        // Классификация ошибок, которые yt-dlp пишет в stderr.
        let privateError = MediaErrorClassifier.classify(
            stderr: "ERROR: [youtube] x: Private video. Sign in if you've been granted access",
            platform: .youtube
        )
        if case .authenticationRequired = privateError {
            check(true, "18. Закрытая публикация → требуется авторизация")
        } else {
            check(false, "18. Private video не распознан")
        }

        let unavailable = MediaErrorClassifier.classify(
            stderr: "ERROR: [youtube] x: Video unavailable",
            platform: .youtube
        )
        if case .unavailable = unavailable {
            check(true, "19. Недоступная публикация → unavailable")
        } else {
            check(false, "19. Video unavailable не распознан")
        }

        let drm = MediaErrorClassifier.classify(
            stderr: "ERROR: This video is DRM protected",
            platform: .youtube
        )
        if case .unavailable(let message) = drm {
            check(message.lowercased().contains("drm"), "20. DRM не обходится и объясняется")
        } else {
            check(false, "20. DRM не распознан")
        }

        let sanitized = MediaErrorClassifier.sanitizedMessage(
            "ERROR: failed https://cdn.example/video?token=SECRET&expire=1 cookie: abc"
        )
        check(!sanitized.contains("SECRET"), "21. Временные URL/секреты вычищаются из ошибок")
        check(!sanitized.contains("abc"), "21a. Cookies не попадают в диагностику")

        return Fixtures(
            landscape: landscape ?? noSize!,
            vertical: vertical ?? landscape!,
            uhd: uhd ?? landscape!,
            combined: combined ?? landscape!,
            webmOnly: webmOnly ?? landscape!,
            h264Only: h264Only ?? landscape!,
            noSize: noSize ?? landscape!,
            opusOnly: opusOnly ?? landscape!
        )
    }

    // MARK: - Selection

    @MainActor
    private static func verifyFormatSelection(
        _ check: @MainActor (Bool, String) -> Void,
        fixtures: Fixtures
    ) {
        var options = MediaDownloadOptions()

        if let selection = try? MediaFormatSelector.select(metadata: fixtures.uhd, options: options) {
            check(selection.videoFormat?.effectiveHeight == 2160, "22. «Максимальное» выбирает 2160p")
            check(selection.expectedExtension == "mkv", "22a. VP9+Opus в «Авто» → MKV без перекодирования")
            check(selection.audioFormat != nil, "22b. Отдельная аудиодорожка выбрана")
        } else {
            check(false, "22. Максимальное качество не выбрано")
        }

        options.videoQualityHeight = 1080
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.uhd, options: options) {
            check(selection.videoFormat?.effectiveHeight == 1080, "23. Конкретное 1080p выбрано")
        } else {
            check(false, "23. 1080p не выбрано")
        }

        options.videoQualityHeight = 4320
        do {
            _ = try MediaFormatSelector.select(metadata: fixtures.uhd, options: options)
            check(false, "24. Недоступное качество должно отклоняться")
        } catch let error as MediaError {
            if case .qualityUnavailable(4320) = error {
                check(true, "24. Нет скрытого снижения качества")
            } else {
                check(false, "24. Неожиданная ошибка качества")
            }
        } catch {
            check(false, "24. Неожиданная ошибка")
        }

        options = MediaDownloadOptions()
        options.videoQualityHeight = 1080
        options.container = .mp4
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) {
            check(selection.videoFormat?.videoCodec == "h264", "25. MP4 предпочитает H.264")
            check(selection.audioFormat?.audioCodec == "aac", "25a. MP4 предпочитает AAC")
            check(selection.expectedExtension == "mp4", "25b. Итоговое расширение MP4")
        } else {
            check(false, "25. MP4 не выбран")
        }

        options.container = .mkv
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) {
            check(selection.expectedExtension == "mkv", "26. MKV доступен как гибкий контейнер")
        } else {
            check(false, "26. MKV не выбран")
        }

        options = MediaDownloadOptions()
        options.container = .webm
        do {
            _ = try MediaFormatSelector.select(metadata: fixtures.h264Only, options: options)
            check(false, "27. WebM из H.264 должен отклоняться")
        } catch let error as MediaError {
            if case .incompatibleContainer = error {
                check(true, "27. Несовместимый контейнер не маскируется")
            } else {
                check(false, "27. Неожиданная ошибка контейнера")
            }
        } catch {
            check(false, "27. Неожиданная ошибка")
        }

        options = MediaDownloadOptions()
        options.container = .mp4
        do {
            _ = try MediaFormatSelector.select(metadata: fixtures.webmOnly, options: options)
            check(false, "28. MP4 из VP8/Vorbis должен отклоняться")
        } catch let error as MediaError {
            if case .incompatibleContainer = error {
                check(true, "28. Невозможная комбинация отклоняется")
            } else {
                check(false, "28. Неожиданная ошибка")
            }
        } catch {
            check(false, "28. Неожиданная ошибка")
        }

        options = MediaDownloadOptions()
        options.container = .webm
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.webmOnly, options: options) {
            check(selection.expectedExtension == "webm", "29. WebM выбирается при совместимых потоках")
        } else {
            check(false, "29. Совместимый WebM не выбран")
        }

        // Аудио.
        options = MediaDownloadOptions()
        options.mode = .audio
        options.audioFormat = .original
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) {
            check(selection.requiresAudioConversion == false, "30. Оригинальное аудио без перекодирования")
            check(selection.audioFormat?.audioCodec == "aac", "30a. AAC выбран как лучший")
            check(selection.expectedExtension == "m4a", "30b. Контейнер источника сохранён")
        } else {
            check(false, "30. Оригинальное аудио не выбрано")
        }

        options.audioFormat = .mp3
        options.mp3Bitrate = 320
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) {
            check(selection.expectedExtension == "mp3", "31. MP3 выбран")
            check(selection.requiresAudioConversion, "31a. MP3 помечает перекодирование")
            check(selection.warnings.contains(where: { $0.contains("320") }), "31b. Битрейт MP3 показан")
        } else {
            check(false, "31. MP3 не выбран")
        }

        options.audioFormat = .m4a
        options.mode = .audio
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) {
            check(!selection.requiresAudioConversion, "32. AAC в M4A без перекодирования")
        } else {
            check(false, "32. M4A из AAC не выбран")
        }

        if let selection = try? MediaFormatSelector.select(metadata: fixtures.opusOnly, options: options) {
            check(selection.requiresAudioConversion, "33. Opus → M4A помечает конвертацию")
            check(selection.warnings.contains(where: { $0.contains("does not improve") }),
                  "33a. Увеличение битрейта не выдаётся за улучшение")
        } else {
            check(false, "33. M4A из Opus не выбран")
        }

        options = MediaDownloadOptions()
        options.videoQualityHeight = 1080
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.vertical, options: options) {
            check(selection.videoFormat?.effectiveHeight == 1080, "34. Вертикальное 1080p выбирается корректно")
            check(selection.warnings.contains(where: { $0.contains("Vertical") }),
                  "34a. Вертикальное видео объясняется")
        } else {
            check(false, "34. Вертикальное 1080p не выбрано")
        }

        options = MediaDownloadOptions()
        if let selection = try? MediaFormatSelector.select(metadata: fixtures.combined, options: options) {
            check(selection.videoFormat?.hasAudio == true && selection.audioFormat == nil,
                  "35. Совмещённый поток не требует второго запроса")
        } else {
            check(false, "35. Совмещённый поток не выбран")
        }
    }

    // MARK: - Progress

    @MainActor
    private static func verifyProgress(_ check: @MainActor (Bool, String) -> Void) {
        let tracker = MediaProgressTracker(
            videoFormatID: "137",
            audioFormatID: "140",
            knownTotal: 2000
        )

        let videoLine = """
        DD_PROGRESS {"status":"downloading","downloaded_bytes":500,"total_bytes":1000,"filename":"/tmp/source.f137.mp4","speed":1000,"eta":1}
        """
        if let event = tracker.consume(line: videoLine) {
            check(event.stage == .downloadingVideo, "36. Этап «Скачивание видео»")
            check(event.bytes == 500 && event.totalBytes == 2000, "36a. Общий прогресс учитывает выбранный объём")
            check(event.indeterminate == false, "36b. Прогресс определён")
        } else {
            check(false, "36. Строка прогресса не разобрана")
        }

        let finishedVideo = """
        DD_PROGRESS {"status":"finished","downloaded_bytes":1000,"total_bytes":1000,"filename":"/tmp/source.f137.mp4"}
        """
        _ = tracker.consume(line: finishedVideo)

        let audioLine = """
        DD_PROGRESS {"status":"downloading","downloaded_bytes":250,"total_bytes":1000,"filename":"/tmp/source.f140.m4a"}
        """
        if let event = tracker.consume(line: audioLine) {
            check(event.stage == .downloadingAudio, "37. Этап «Скачивание аудио»")
            check(event.bytes == 1250, "37a. Байты потоков суммируются")
        } else {
            check(false, "37. Аудиопрогресс не разобран")
        }

        let merge = "DD_PP {\"status\":\"started\",\"postprocessor\":\"Merger\"}"
        if let event = tracker.consume(line: merge) {
            check(event.stage == .merging, "38. Этап «Объединение»")
            check(event.indeterminate, "38a. Постобработка — неопределённый прогресс")
        } else {
            check(false, "38. Постобработка не разобрана")
        }

        let convert = "DD_PP {\"status\":\"started\",\"postprocessor\":\"FFmpegExtractAudio\"}"
        if let event = tracker.consume(line: convert) {
            check(event.stage == .converting, "39. Этап «Конвертация»")
        } else {
            check(false, "39. Конвертация не разобрана")
        }

        let file = "DD_FILE {\"filepath\":\"/tmp/source.mp4\",\"title\":\"T\",\"width\":1920,\"height\":1080,\"ext\":\"mp4\"}"
        if let event = tracker.consume(line: file) {
            check(event.stage == .finishing && event.indeterminate, "40. Завершение после файла")
        } else {
            check(false, "40. DD_FILE не разобран")
        }

        if let parsed = MediaOutputParser.parse(line: file) {
            check(parsed.filePath == "/tmp/source.mp4", "41. Итоговый путь извлечён из JSON")
            check(parsed.width == 1920 && parsed.ext == "mp4", "41a. Параметры файла извлечены")
        } else {
            check(false, "41. Итоговый файл не разобран")
        }

        check(tracker.consume(line: "DD_PROGRESS {broken") == nil, "42. Повреждённая строка прогресса игнорируется")

        let unknownTracker = MediaProgressTracker(videoFormatID: nil, audioFormatID: nil, knownTotal: nil)
        let unknown = """
        DD_PROGRESS {"status":"downloading","downloaded_bytes":100,"filename":"/tmp/source.mp4"}
        """
        if let event = unknownTracker.consume(line: unknown) {
            check(event.indeterminate, "43. Неизвестный общий размер → неопределённый прогресс")
        } else {
            check(false, "43. Неизвестный прогресс не разобран")
        }

        let accumulator = LineAccumulator()
        let lines = accumulator.consume("one\ntw")
        let rest = accumulator.consume("o\n")
        check(lines == ["one"] && rest == ["two"], "44. Поток stdout буферизуется построчно")
    }

    // MARK: - Files

    @MainActor
    private static func verifyMediaExport(_ check: @MainActor (Bool, String) -> Void) async {
        let page = httpURL("https://www.youtube.com/watch?v=export")
        let tracks: [[String: Any]] = [
            ["format_id": "137", "ext": "mp4", "acodec": "none", "vcodec": "avc1", "height": 1080],
            ["format_id": "140", "ext": "m4a", "acodec": "aac", "vcodec": "none", "language": "en", "abr": 320],
            ["format_id": "141", "ext": "m4a", "acodec": "aac", "vcodec": "none", "language": "de", "abr": 96]
        ]
        let vtt = [["ext": "vtt"]]
        let input: [String: Any] = ["formats": tracks, "subtitles": ["en": vtt, "../en": vtt, "all": vtt],
                                    "automatic_captions": ["de": vtt, "ja": [["ext": "unconvertible"]]]]
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        do {
            let media = try MediaMetadataParser.parse(data: JSONSerialization.data(withJSONObject: input),
                                                      requestedURL: page, platform: .youtube)
            check(media.audioLanguages == ["de", "en"] && media.subtitleLanguages == ["de", "en"],
                  "Export: only real, safely named audio and subtitle tracks are offered")
            let cache = MediaMetadataCache()
            cache.store(media, url: page, platform: .youtube, authContext: "export")
            check(cache.lookup(url: page, platform: .youtube, authContext: "export")?.subtitleLanguages == ["de", "en"],
                  "Export: cached metadata retains subtitle choices")
            var options = MediaDownloadOptions()
            options.audioLanguage = "de"
            options.subtitleLanguage = "en"
            options.saveCover = true
            let combined = try MediaFormatSelector.select(metadata: media, options: options)
            check(combined.formatExpression == "137+141", "Export: selected language wins over a higher-bitrate track")
            options.audioLanguage = "fr"
            check((try? MediaFormatSelector.select(metadata: media, options: options)) == nil,
                  "Export: missing audio language fails without silently substituting another")
            options.audioLanguage = "de"
            options.subtitleLanguage = "all"
            check((try? MediaFormatSelector.select(metadata: media, options: options)) == nil,
                  "Export: subtitle wildcard cannot enter a download")
            options.subtitleLanguage = "en"
            options.mode = .audio
            options.audioFormat = .wav
            options.wavSampleRate = .hz48000
            options.wavChannels = .stereo
            let registry = ProviderRegistry(registerBuiltIns: false)
            registry.register(provider: ProviderRegistry.mediaProvider, resolver: FakeMediaResolver { _ in media })
            let vm = LinkDownloadViewModel(registry: registry, initialText: page.absoluteString, cookieStore: FakeCookieStore())
            await vm.resolveCurrentLink()
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let existingCover = root.appendingPathComponent(MediaFileNaming.safeBaseName(media.title) + ".cover.jpg")
            try Data("keep".utf8).write(to: existingCover)
            vm.destinationDirectory = root
            vm.mediaOptions = options
            guard let request = vm.buildDownloadRequests().first else { check(false, "Export: media card failed to enqueue"); return }
            let job = DownloadJob(request: request)
            let retry = DownloadRequest(job: job)
            let transferID = request.metadata["mediaTransferID"]
            check(request.destinationURL.lastPathComponent.contains("(2)") && (try? Data(contentsOf: existingCover)) == Data("keep".utf8),
                  "Export: the media card reserves a common basename for the media and sidecars")
            check(YTDLPDownloadEngine.options(from: retry.metadata) == options && transferID != nil
                  && retry.metadata["mediaTransferID"] == transferID && vm.buildDownloadRequests().first?.metadata["mediaTransferID"] != transferID,
                  "Export: separate requests get independent work folders and history retry preserves its folder")
            let selected = try MediaFormatSelector.select(metadata: media, options: options)
            check(selected.formatExpression == "141", "Export: audio-only downloads select the requested language")
            check(YTDLPDownloadEngine.options(from: YTDLPDownloadEngine.metadataDictionary(options: options)) == options,
                  "Export: queued and retried jobs preserve all export options")
            check(YTDLPDownloadEngine.options(from: [:]) == MediaDownloadOptions(),
                  "Export: older jobs retain their default options")
            check(MediaFileFinalizer.uniqueDirectoryKey(url: page, options: options) !=
                    MediaFileFinalizer.uniqueDirectoryKey(url: page, options: MediaDownloadOptions()),
                  "Export: incompatible requests use separate partial downloads")
            let tool = URL(fileURLWithPath: "/tmp/test-tool")
            let args = YTDLPService.downloadArguments(url: page, selection: selected, options: options,
                tools: MediaToolPaths(ytDlp: tool, ffmpeg: tool, ffprobe: tool, quickJS: nil),
                proxyURL: "http://127.0.0.1:1", workingDirectory: root, cookieFile: nil)
            check(args.contains("subtitle:captions.%(ext)s") && args.contains("thumbnail:cover.%(ext)s")
                  && args.contains("ExtractAudio+ffmpeg_o:-rf64 auto -ar 48000 -ac 2"),
                  "Export: yt-dlp receives stable sidecar names and typed FFmpeg settings")
            let stream: [String: Any] = ["codec_type": "audio", "codec_name": "pcm_s16le", "channels": 2, "sample_rate": "48000"]
            let probe = try MediaFileVerifier.parse(JSONSerialization.data(withJSONObject: ["streams": [stream], "format": ["format_name": "wav"]]))
            try MediaFileVerifier.verify(probe, options: options, selection: selected, actualExtension: "wav")
            options.wavChannels = .mono
            check((try? MediaFileVerifier.verify(probe, options: options, selection: selected, actualExtension: "wav")) == nil,
                  "Export: FFprobe detects a WAV channel count that differs from the selection")

            let work = root.appendingPathComponent("working")
            try manager.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent("source.wav")
            let cover = work.appendingPathComponent("cover.jpg")
            let captions = work.appendingPathComponent("captions.en.srt")
            try Data("file".utf8).write(to: source)
            let validSRT = Data("1\n00:00:00,000 --> 00:00:00,400\nExample\n".utf8)
            let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYzLjI4LjEwMAD/2wBDAAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABMAAEBAAAAAAAAAAAAAAAAAAAABgEBAQAAAAAAAAAAAAAAAAAABgcQAQAAAAAAAAAAAAAAAAAAAAARAQAAAAAAAAAAAAAAAAAAAAD/wAARCAACAAIDASIAAhEAAxEA/9oADAMBAAIRAxEAPwCLAFF/f//Z")!
            try validSRT.write(to: captions)
            let destination = root.appendingPathComponent("result/Concert.wav")
            let coverOut = destination.deletingPathExtension().appendingPathExtension("cover.jpg")
            let captionsOut = destination.deletingPathExtension().appendingPathExtension("en.srt")
            func publish() throws {
                try MediaFileFinalizer.publishMedia(from: source, to: destination, in: work,
                                                    options: options, allowOverwrite: false)
            }
            check((try? publish()) == nil && !manager.fileExists(atPath: captionsOut.path)
                  && !manager.fileExists(atPath: destination.path), "Export: missing cover rolls back staged sidecars")
            try jpeg.write(to: cover)
            try Data("someone else's file".utf8).write(to: coverOut)
            check((try? publish()) == nil && (try? Data(contentsOf: coverOut)) == Data("someone else's file".utf8)
                  && !manager.fileExists(atPath: captionsOut.path), "Export: a conflicting sidecar remains intact")
            try manager.removeItem(at: coverOut)
            try manager.removeItem(at: cover)
            try manager.createSymbolicLink(at: cover, withDestinationURL: captions)
            check((try? publish()) == nil && !manager.fileExists(atPath: captionsOut.path),
                  "Export: a symbolic link cannot be published as a sidecar")
            try manager.removeItem(at: cover)
            try jpeg.write(to: cover)
            try Data("not a subtitle".utf8).write(to: captions)
            check((try? publish()) == nil && !manager.fileExists(atPath: destination.path),
                  "Export: malformed subtitle content fails before publishing the media")
            try validSRT.write(to: captions)
            try Data("not a JPEG".utf8).write(to: cover)
            check((try? publish()) == nil && !manager.fileExists(atPath: captionsOut.path),
                  "Export: malformed cover content rolls back the subtitle")
            try jpeg.write(to: cover)
            try publish()
            let names = try manager.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path).sorted()
            check(names == ["Concert.cover.jpg", "Concert.en.srt", "Concert.wav"],
                  "Export: retry publishes the primary file and both companions next to it")
            options.wavChannels = .stereo
            try await verifyOfflineMediaExport(in: root, jpeg: jpeg, options: options, selection: selected)
            check(true, "Export: bundled yt-dlp and FFmpeg rendered JPEG, SRT and a 48 kHz stereo WAV using production arguments")
        } catch { check(false, "Export failed: \(error)") }
    }

    @MainActor
    private static func verifyOfflineMediaExport(
        in root: URL, jpeg: Data, options: MediaDownloadOptions, selection: MediaFormatSelection
    ) async throws {
        let folder = URL(fileURLWithPath: "Vendor/Binaries", isDirectory: true)
        let tools = MediaToolPaths(ytDlp: folder.appendingPathComponent("yt-dlp"), ffmpeg: folder.appendingPathComponent("ffmpeg"),
                                   ffprobe: folder.appendingPathComponent("ffprobe"), quickJS: folder.appendingPathComponent("qjs"))
        let source = root.appendingPathComponent("tone.m4a"), cover = root.appendingPathComponent("art.jpg")
        let captions = root.appendingPathComponent("English.vtt"), info = root.appendingPathComponent("fixture.json")
        let work = root.appendingPathComponent("transcoded", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        func run(_ executable: URL, _ args: [String]) async throws -> ProcessResult {
            let result = try await ProcessRunner.shared.run(executableURL: executable, arguments: args, timeout: 60,
                environment: ["HOME": root.path, "PATH": tools.helpersDirectory.path + ":/usr/bin:/bin"], terminateProcessTree: true)
            guard result.exitCode == 0, !result.timedOut else { throw MediaError.downloadFailed(result.stderrText) }
            return result
        }
        _ = try await run(tools.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "sine=d=0.4", "-c:a", "aac", source.path])
        try jpeg.write(to: cover)
        try Data("WEBVTT\n\n00:00:00.000 --> 00:00:00.300\nHello\n".utf8).write(to: captions)
        let page = httpURL("https://www.youtube.com/watch?v=export")
        let format = ["format_id": selection.formatExpression, "url": source.absoluteString, "ext": "m4a",
                      "acodec": "aac", "vcodec": "none", "language": "de"]
        let json: [String: Any] = ["id": "export", "title": "Concert", "extractor": "Generic", "extractor_key": "Generic",
                                    "webpage_url": page.absoluteString, "formats": [format], "thumbnail": cover.absoluteString,
                                    "subtitles": ["en": [["ext": "vtt", "url": captions.absoluteString]]]]
        try JSONSerialization.data(withJSONObject: json).write(to: info)
        var args = YTDLPService.downloadArguments(url: page, selection: selection, options: options, tools: tools,
                                                   proxyURL: "http://127.0.0.1:1", workingDirectory: work, cookieFile: nil)
        // Only the offline fixture accepts local inputs. The child and FFmpeg have no network access.
        args.removeLast(2)
        args += ["--enable-file-urls", "--load-info-json", info.path]
        let result = try await run(MediaNetworkSandbox.executableURL,
                                   ["-p", "(version 1)(allow default)(deny network*)", tools.ytDlp.path] + args)
        guard let reported = result.stdoutText.components(separatedBy: .newlines).compactMap(MediaOutputParser.parse(line:)).last else {
            throw MediaError.outputMissing
        }
        let output = try MediaFileFinalizer.verifiedSourcePath(reported: reported.filePath, workingDirectory: work)
        let probe = try await run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", "file", "-show_streams", "-show_format", "-of", "json", output.path])
        try MediaFileVerifier.verify(MediaFileVerifier.parse(probe.stdout), options: options, selection: selection, actualExtension: output.pathExtension)
        let destination = root.appendingPathComponent("actual/Concert.wav")
        try MediaFileFinalizer.publishMedia(from: output, to: destination, in: work, options: options, allowOverwrite: false)
        let directory = destination.deletingLastPathComponent()
        guard try Data(contentsOf: directory.appendingPathComponent("Concert.cover.jpg")) == jpeg,
              try String(contentsOf: directory.appendingPathComponent("Concert.en.srt"), encoding: .utf8).contains("Hello") else {
            throw MediaError.outputMissing
        }
    }

    @MainActor
    private static func verifyFileHandling(_ check: @MainActor (Bool, String) -> Void) {
        let badName = MediaFileNaming.safeBaseName("  ../evil/name: test\u{0}  ")
        check(!badName.contains("/") && !badName.contains(":") && !badName.hasPrefix("."),
              "45. Path traversal и управляющие символы удалены")
        check(badName.contains("evil") && badName.contains("test"), "45a. Содержательная часть имени сохранена")

        let unicode = MediaFileNaming.safeBaseName("Привет 世界 — видео")
        check(unicode.contains("Привет") && unicode.contains("世界"), "46. Unicode сохраняется")

        let long = MediaFileNaming.safeBaseName(String(repeating: "a", count: 300))
        check(long.count <= MediaFileNaming.maxBaseLength, "47. Длина имени ограничена")

        let dotName = MediaFileNaming.safeBaseName("..")
        check(!dotName.isEmpty && dotName != ".." && !dotName.hasPrefix("."), "48. Имя не может быть «..»")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify9a-files-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let existing = directory.appendingPathComponent("Video.mp4")
        try? Data("x".utf8).write(to: existing)
        var used: Set<String> = []
        let unique = MediaFileNaming.uniqueDestination(
            baseName: "Video",
            extension: "mp4",
            in: directory,
            usedNames: &used
        )
        check(unique.lastPathComponent == "Video (2).mp4", "49. Существующий файл не перезаписывается")
        let second = MediaFileNaming.uniqueDestination(
            baseName: "Video",
            extension: "mp4",
            in: directory,
            usedNames: &used
        )
        check(second.lastPathComponent == "Video (3).mp4", "49a. Уникальность в пределах окна")

        let inside = directory.appendingPathComponent("source.mp4")
        try? Data("data".utf8).write(to: inside)
        do {
            let resolved = try MediaFileFinalizer.verifiedSourcePath(
                reported: inside.path,
                workingDirectory: directory
            )
            check(resolved.lastPathComponent == "source.mp4", "50. Файл внутри рабочей папки принят")
        } catch {
            check(false, "50. Файл внутри папки отклонён: \(error)")
        }

        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("outside-\(UUID().uuidString).mp4")
        try? Data("data".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        do {
            _ = try MediaFileFinalizer.verifiedSourcePath(
                reported: outside.path,
                workingDirectory: directory
            )
            check(false, "51. Файл вне рабочей папки должен отклоняться")
        } catch let error as MediaError {
            check(error == .outputOutsideWorkingDirectory, "51. Path traversal итогового файла заблокирован")
        } catch {
            check(false, "51. Неожиданная ошибка пути")
        }

        let empty = directory.appendingPathComponent("empty.mp4")
        try? Data().write(to: empty)
        do {
            _ = try MediaFileFinalizer.verifiedSourcePath(reported: empty.path, workingDirectory: directory)
            check(false, "52. Пустой файл должен отклоняться")
        } catch let error as MediaError {
            if case .fileVerificationFailed = error {
                check(true, "52. Пустой итоговый файл отклонён")
            } else {
                check(false, "52. Неожиданная ошибка пустого файла")
            }
        } catch {
            check(false, "52. Неожиданная ошибка")
        }

        let destination = directory.appendingPathComponent("final.mp4")
        do {
            try MediaFileFinalizer.move(from: inside, to: destination, allowOverwrite: false)
            check(FileManager.default.fileExists(atPath: destination.path), "53. Итоговый файл перенесён")
        } catch {
            check(false, "53. Перенос не выполнен: \(error)")
        }

        try? Data("other".utf8).write(to: inside)
        do {
            try MediaFileFinalizer.move(from: inside, to: destination, allowOverwrite: false)
            check(false, "54. Перезапись без разрешения должна отклоняться")
        } catch let error as MediaError {
            if case .destinationExists = error {
                check(true, "54. Перезапись заблокирована")
            } else {
                check(false, "54. Неожиданная ошибка перезаписи")
            }
        } catch {
            check(false, "54. Неожиданная ошибка")
        }

        let key1 = MediaFileFinalizer.uniqueDirectoryKey(
            url: httpURL("https://www.youtube.com/watch?v=x"),
            options: MediaDownloadOptions()
        )
        let key2 = MediaFileFinalizer.uniqueDirectoryKey(
            url: httpURL("https://www.youtube.com/watch?v=x"),
            options: MediaDownloadOptions()
        )
        check(key1 == key2 && key1.count == 16, "55. Рабочий каталог стабилен для повтора")
        var changed = MediaDownloadOptions()
        changed.videoQualityHeight = 720
        let key3 = MediaFileFinalizer.uniqueDirectoryKey(
            url: httpURL("https://www.youtube.com/watch?v=x"),
            options: changed
        )
        check(key3 != key1, "55a. Разные параметры не смешивают part-файлы")

        // Cookies-валидация без Keychain.
        let validCookies = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tabc\n"
        check((try? MediaCookieStore.validate(validCookies)) != nil, "56. Netscape cookies принимаются")
        check((try? MediaCookieStore.validate("not a cookie file")) == nil, "56a. Произвольный файл отклоняется")
        let tempCookie = try? MediaCookieStore.writeTemporaryFile(cookies: validCookies, in: directory)
        if let tempCookie {
            let attrs = try? FileManager.default.attributesOfItem(atPath: tempCookie.path)
            let permissions = (attrs?[.posixPermissions] as? NSNumber)?.intValue
            check(permissions == 0o600, "56b. Временный cookies-файл имеет права 0600")
            try? FileManager.default.removeItem(at: tempCookie)
        } else {
            check(false, "56b. Временный cookies-файл не создан")
        }
    }

    // MARK: - Security

    /// Отмена должна завершать не только yt-dlp, но и его дочерние процессы.
    @MainActor
    private static func verifyCancellation(_ check: @MainActor (Bool, String) -> Void) async {
        let task = Task {
            try await ProcessRunner.shared.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "sleep 30 & wait"],
                timeout: 60,
                environment: ["PATH": "/usr/bin:/bin"],
                terminateProcessTree: true
            )
        }

        var sleepPID: pid_t?
        for _ in 0..<40 {
            if let shell = childPIDs(of: getpid()).first,
               let child = childPIDs(of: shell).first {
                sleepPID = child
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        task.cancel()
        _ = try? await task.value
        guard let sleepPID else {
            check(false, "83. Тест отмены: дочерний процесс не запустился")
            return
        }
        var alive = true
        for _ in 0..<20 {
            if kill(sleepPID, 0) != 0 {
                alive = false
                break
            }
            usleep(100_000)
        }
        check(!alive, "83. Отмена завершает дочерние процессы (FFmpeg/sleep)")
    }

    @MainActor
    private static func verifyResumeIntegrityAndCleanup(
        _ check: @MainActor (Bool, String) -> Void,
        fixtures: Fixtures
    ) async {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("verify9a-resume-\(UUID().uuidString)", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let page = httpURL("https://www.youtube.com/watch?v=resumepin")

        // 1. Format ID pinning across restart + fallback when pinned format disappears.
        do {
            let pinDir = root.appendingPathComponent("pin-work", isDirectory: true)
            try manager.createDirectory(at: pinDir, withIntermediateDirectories: true)

            let f137 = MediaFormat(
                formatID: "137", ext: "mp4", width: 1920, height: 1080, fps: 30,
                videoCodec: "h264", audioCodec: nil, totalBitrate: 4500, audioBitrate: nil,
                fileSize: 100_000_000, fileSizeApprox: nil, formatNote: nil, language: nil, hasDRM: false
            )
            let f140 = MediaFormat(
                formatID: "140", ext: "m4a", width: nil, height: nil, fps: nil,
                videoCodec: nil, audioCodec: "aac", totalBitrate: nil, audioBitrate: 128,
                fileSize: 10_000_000, fileSizeApprox: nil, formatNote: nil, language: nil, hasDRM: false
            )
            let f315 = MediaFormat(
                formatID: "315", ext: "webm", width: 3840, height: 2160, fps: 60,
                videoCodec: "vp9", audioCodec: nil, totalBitrate: 14000, audioBitrate: nil,
                fileSize: 500_000_000, fileSizeApprox: nil, formatNote: nil, language: nil, hasDRM: false
            )
            let f251 = MediaFormat(
                formatID: "251", ext: "webm", width: nil, height: nil, fps: nil,
                videoCodec: nil, audioCodec: "opus", totalBitrate: nil, audioBitrate: 160,
                fileSize: 12_000_000, fileSizeApprox: nil, formatNote: nil, language: nil, hasDRM: false
            )

            let meta1 = MediaMetadata(
                platform: .youtube, title: "Pin Test", author: nil, duration: 300,
                thumbnailURL: nil, webpageURL: page, extractorKey: "Youtube",
                formats: [f137, f140]
            )
            let options = MediaDownloadOptions()
            let initial = try MediaResumeFormatPin.selectAndPersist(
                metadata: meta1, options: options, workingDirectory: pinDir
            )
            let pinFile = MediaResumeFormatPin.fileURL(in: pinDir)
            let attrs = try? manager.attributesOfItem(atPath: pinFile.path)
            let permissions = (attrs?[.posixPermissions] as? NSNumber)?.intValue
            check(initial.videoFormat?.formatID == "137" && initial.audioFormat?.formatID == "140"
                  && permissions == 0o600,
                  "Resume pin: saves initial format IDs with 0600 permissions")

            // After restart: new higher quality (315+251) appears, but pinned 137+140 must win.
            let meta2 = MediaMetadata(
                platform: .youtube, title: "Pin Test", author: nil, duration: 300,
                thumbnailURL: nil, webpageURL: page, extractorKey: "Youtube",
                formats: [f315, f251, f137, f140]
            )
            let resumed = try MediaResumeFormatPin.selectAndPersist(
                metadata: meta2, options: options, workingDirectory: pinDir
            )
            check(resumed.videoFormat?.formatID == "137" && resumed.audioFormat?.formatID == "140",
                  "Resume pin: preserves pinned format IDs across restart despite newer formats")

            // When pinned video format 137 disappears, fall back cleanly and update resume-formats.json.
            let meta3 = MediaMetadata(
                platform: .youtube, title: "Pin Test", author: nil, duration: 300,
                thumbnailURL: nil, webpageURL: page, extractorKey: "Youtube",
                formats: [f315, f251, f140]
            )
            let fallback = try MediaResumeFormatPin.selectAndPersist(
                metadata: meta3, options: options, workingDirectory: pinDir
            )
            let updatedPin = MediaResumeFormatPin.load(from: pinDir)
            check(fallback.videoFormat?.formatID == "315" && fallback.audioFormat?.formatID == "251"
                  && updatedPin?.videoFormatID == "315" && updatedPin?.audioFormatID == "251",
                  "Resume pin: falls back cleanly and updates resume-formats.json when pinned format vanishes")

            // Corrupt resume-formats.json recovers gracefully.
            try Data("{not-json".utf8).write(to: pinFile)
            let recoveredPin = try MediaResumeFormatPin.selectAndPersist(
                metadata: meta3, options: options, workingDirectory: pinDir
            )
            check(recoveredPin.videoFormat?.formatID == "315" && MediaResumeFormatPin.load(from: pinDir)?.videoFormatID == "315",
                  "Resume pin: corrupt resume-formats.json falls back cleanly")
        } catch {
            check(false, "Resume pin failed: \(error)")
        }

        // 2. Stale/truncated post-processed files sanitization and verified recovery.
        do {
            let fakeFFprobe = root.appendingPathComponent("fake-ffprobe")
            let modeFile = root.appendingPathComponent("ffprobe-mode")
            let ffprobeScript = """
            #!/bin/sh
            MODE=$(cat "\(modeFile.path)" 2>/dev/null)
            case "$MODE" in
              truncated_mp4)
                printf '{"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080},{"codec_type":"audio","codec_name":"aac"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"12.0"}}\\n'
                ;;
              valid_mp4)
                printf '{"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080},{"codec_type":"audio","codec_name":"aac"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"298.0"}}\\n'
                ;;
              valid_flac)
                printf '{"streams":[{"codec_type":"audio","codec_name":"flac"}],"format":{"format_name":"flac","duration":"298.0"}}\\n'
                ;;
              *)
                exit 1
                ;;
            esac
            """
            try Data(ffprobeScript.utf8).write(to: fakeFFprobe)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeFFprobe.path)

            let tools = MediaToolPaths(
                ytDlp: fakeFFprobe, ffmpeg: fakeFFprobe, ffprobe: fakeFFprobe, quickJS: nil
            )
            let mediaRoot = root.appendingPathComponent("media-work", isDirectory: true)
            try manager.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
            let engine = YTDLPDownloadEngine(
                service: YTDLPService(toolsProvider: StaticMediaTools(paths: tools)),
                workingRootProvider: { mediaRoot }
            )

            // 2a. Stale source.temp.* and half-merged source.mp4 alongside source.f* / .part / .ytdl.
            var videoOptions = MediaDownloadOptions()
            videoOptions.videoQualityHeight = 1080
            videoOptions.container = .mp4
            let videoSelection = try MediaFormatSelector.select(metadata: fixtures.landscape, options: videoOptions)

            let workA = mediaRoot.appendingPathComponent("case-a", isDirectory: true)
            try manager.createDirectory(at: workA, withIntermediateDirectories: true)
            let tempMerge = workA.appendingPathComponent("source.temp.mp4")
            let staleMP4 = workA.appendingPathComponent("source.mp4")
            let partFile = workA.appendingPathComponent("source.f137.mp4.part")
            let ytdlFile = workA.appendingPathComponent("source.f137.mp4.ytdl")
            let streamAudio = workA.appendingPathComponent("source.f140.m4a")
            let pinKeep = workA.appendingPathComponent("resume-formats.json")
            for f in [tempMerge, staleMP4, partFile, ytdlFile, streamAudio, pinKeep] {
                try Data("bytes".utf8).write(to: f)
            }
            let recA = try await engine.sanitizeWorkingDirectory(
                workA, tools: tools, options: videoOptions, selection: videoSelection, expectedDuration: 300
            )
            check(recA == nil
                  && !manager.fileExists(atPath: tempMerge.path)
                  && !manager.fileExists(atPath: staleMP4.path)
                  && manager.fileExists(atPath: partFile.path)
                  && manager.fileExists(atPath: ytdlFile.path)
                  && manager.fileExists(atPath: streamAudio.path)
                  && manager.fileExists(atPath: pinKeep.path),
                  "Sanitize: removes source.temp.* and half-merged source.mp4 while preserving .part/.ytdl/source.f*")

            // 2b. Truncated source.mp3 alongside preserved source.m4a stream.
            var mp3Options = MediaDownloadOptions()
            mp3Options.mode = .audio
            mp3Options.audioFormat = .mp3
            mp3Options.mp3Bitrate = 192
            let mp3Selection = try MediaFormatSelector.select(metadata: fixtures.landscape, options: mp3Options)

            let workB = mediaRoot.appendingPathComponent("case-b", isDirectory: true)
            try manager.createDirectory(at: workB, withIntermediateDirectories: true)
            let staleTempAudio = workB.appendingPathComponent("source.temp.mp3")
            let halfMP3 = workB.appendingPathComponent("source.mp3")
            let sourceM4A = workB.appendingPathComponent("source.m4a")
            try Data("temp".utf8).write(to: staleTempAudio)
            try Data("partial-mp3".utf8).write(to: halfMP3)
            try Data("full-m4a".utf8).write(to: sourceM4A)
            try Data("valid_mp4".utf8).write(to: modeFile)
            let recB = try await engine.sanitizeWorkingDirectory(
                workB, tools: tools, options: mp3Options, selection: mp3Selection, expectedDuration: 300
            )
            check(recB == nil
                  && !manager.fileExists(atPath: staleTempAudio.path)
                  && !manager.fileExists(atPath: halfMP3.path)
                  && manager.fileExists(atPath: sourceM4A.path),
                  "Sanitize: deletes truncated source.mp3 while keeping preserved source.m4a stream")

            // 2c. Finalized source.mp4 that fails duration verification (12s vs 300s) is deleted.
            let workC = mediaRoot.appendingPathComponent("case-c", isDirectory: true)
            try manager.createDirectory(at: workC, withIntermediateDirectories: true)
            let truncatedFinal = workC.appendingPathComponent("source.mp4")
            try Data("truncated-video".utf8).write(to: truncatedFinal)
            try Data("truncated_mp4".utf8).write(to: modeFile)
            let recC = try await engine.sanitizeWorkingDirectory(
                workC, tools: tools, options: videoOptions, selection: videoSelection, expectedDuration: 300
            )
            check(recC == nil && !manager.fileExists(atPath: truncatedFinal.path),
                  "Sanitize: deletes finalized source.mp4 when FFprobe duration is truncated")

            // 2d. Valid finalized source.mp4 with companions recovers directly; missing companion deletes it.
            let workD = mediaRoot.appendingPathComponent("case-d", isDirectory: true)
            try manager.createDirectory(at: workD, withIntermediateDirectories: true)
            let validFinal = workD.appendingPathComponent("source.mp4")
            try Data("valid-video".utf8).write(to: validFinal)
            try Data("valid_mp4".utf8).write(to: modeFile)
            var companionOptions = videoOptions
            companionOptions.saveCover = true
            let recMissingCover = try await engine.sanitizeWorkingDirectory(
                workD, tools: tools, options: companionOptions, selection: videoSelection, expectedDuration: 300
            )
            check(recMissingCover == nil && !manager.fileExists(atPath: validFinal.path),
                  "Sanitize: deletes finalized source.mp4 if required companion is missing")

            try Data("valid-video".utf8).write(to: validFinal)
            let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYzLjI4LjEwMAD/2wBDAAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABMAAEBAAAAAAAAAAAAAAAAAAAABgEBAQAAAAAAAAAAAAAAAAAABgcQAQAAAAAAAAAAAAAAAAAAAAARAQAAAAAAAAAAAAAAAAAAAAD/wAARCAACAAIDASIAAhEAAxEA/9oADAMBAAIRAxEAPwCLAFF/f//Z")!
            try jpeg.write(to: workD.appendingPathComponent("cover.jpg"))
            let recValid = try await engine.sanitizeWorkingDirectory(
                workD, tools: tools, options: companionOptions, selection: videoSelection, expectedDuration: 300
            )
            check(recValid?.source.lastPathComponent == "source.mp4" && recValid?.actualExtension == "mp4",
                  "Sanitize: recovers already-verified source.mp4 with valid companions for direct publishing")

            // 2e. source.flac must not be confused with source.f<id>.<ext>.
            var flacOptions = MediaDownloadOptions()
            flacOptions.mode = .audio
            flacOptions.audioFormat = .flac
            let flacSelection = try MediaFormatSelector.select(metadata: fixtures.landscape, options: flacOptions)
            let workE = mediaRoot.appendingPathComponent("case-e", isDirectory: true)
            try manager.createDirectory(at: workE, withIntermediateDirectories: true)
            let flacFile = workE.appendingPathComponent("source.flac")
            try Data("valid-flac".utf8).write(to: flacFile)
            try Data("valid_flac".utf8).write(to: modeFile)
            let recFlac = try await engine.sanitizeWorkingDirectory(
                workE, tools: tools, options: flacOptions, selection: flacSelection, expectedDuration: 300
            )
            check(recFlac?.source.lastPathComponent == "source.flac" && recFlac?.actualExtension == "flac",
                  "Sanitize: recognizes finalized source.flac without mistaking it for source.f* stream")

            // 3. cleanupRemovedJob removes media/<transferID> and uniqueDirectoryKey safely.
            let transferID = UUID()
            let transferDir = mediaRoot.appendingPathComponent(transferID.uuidString, isDirectory: true)
            try manager.createDirectory(at: transferDir, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: transferDir.appendingPathComponent("source.mp4.part"))

            var metaDict = YTDLPDownloadEngine.metadataDictionary(options: videoOptions)
            metaDict["mediaTransferID"] = transferID.uuidString
            let transferJob = DownloadJob(
                accountID: "media",
                remoteName: "",
                providerID: .media,
                engineID: .ytdlp,
                resourceType: .video,
                sourcePath: page.absoluteString,
                name: "Cleanup Test",
                isDirectory: false,
                destinationURL: root.appendingPathComponent("Cleanup.mp4"),
                expectedSize: nil,
                allowOverwrite: false,
                metadata: metaDict
            )

            MediaWorkingDirectoryRegistry.activate(transferDir)
            engine.cleanupRemovedJob(transferJob)
            check(manager.fileExists(atPath: transferDir.path),
                  "Cleanup: active working directory is protected from cleanupRemovedJob")
            MediaWorkingDirectoryRegistry.deactivate(transferDir)
            engine.cleanupRemovedJob(transferJob)
            check(!manager.fileExists(atPath: transferDir.path),
                  "Cleanup: cleanupRemovedJob deletes media/<transferID> when job is removed")

            // Legacy job without mediaTransferID uses uniqueDirectoryKey.
            let legacyKey = MediaFileFinalizer.uniqueDirectoryKey(url: page, options: videoOptions)
            let legacyDir = mediaRoot.appendingPathComponent(legacyKey, isDirectory: true)
            try manager.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            let legacyJob = DownloadJob(
                accountID: "media",
                remoteName: "",
                providerID: .media,
                engineID: .ytdlp,
                resourceType: .video,
                sourcePath: page.absoluteString,
                name: "Legacy Cleanup",
                isDirectory: false,
                destinationURL: root.appendingPathComponent("Legacy.mp4"),
                expectedSize: nil,
                allowOverwrite: false,
                metadata: YTDLPDownloadEngine.metadataDictionary(options: videoOptions)
            )
            engine.cleanupRemovedJob(legacyJob)
            check(!manager.fileExists(atPath: legacyDir.path),
                  "Cleanup: cleanupRemovedJob removes uniqueDirectoryKey folder for legacy job")

            // Symlink protection: never follow or delete symlink target.
            let externalDir = root.appendingPathComponent("external-keep", isDirectory: true)
            try manager.createDirectory(at: externalDir, withIntermediateDirectories: true)
            let keepMarker = externalDir.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: keepMarker)
            let symlinkID = UUID()
            let symlinkPath = mediaRoot.appendingPathComponent(symlinkID.uuidString, isDirectory: true)
            try manager.createSymbolicLink(at: symlinkPath, withDestinationURL: externalDir)
            var symlinkMeta = metaDict
            symlinkMeta["mediaTransferID"] = symlinkID.uuidString
            let symlinkJob = DownloadJob(
                accountID: "media",
                remoteName: "",
                providerID: .media,
                engineID: .ytdlp,
                resourceType: .video,
                sourcePath: page.absoluteString,
                name: "Symlink Test",
                isDirectory: false,
                destinationURL: root.appendingPathComponent("Symlink.mp4"),
                expectedSize: nil,
                allowOverwrite: false,
                metadata: symlinkMeta
            )
            engine.cleanupRemovedJob(symlinkJob)
            check(manager.fileExists(atPath: keepMarker.path) && manager.fileExists(atPath: externalDir.path),
                  "Cleanup: symlink in media/ is never followed or deleted")
        } catch {
            check(false, "Sanitize/cleanup tests failed: \(error)")
        }
    }

    @MainActor
    private static func verifySecurity(
        _ check: @MainActor (Bool, String) -> Void,
        fixtures: Fixtures
    ) {
        check(MediaURLPolicy.isPotentiallyAllowed(httpURL("https://www.youtube.com/watch?v=x")),
              "57. YouTube разрешён")
        check(MediaURLPolicy.isPotentiallyAllowed(httpURL("https://youtu.be/x")),
              "57a. youtu.be разрешён")
        check(MediaURLPolicy.isPotentiallyAllowed(httpURL("https://www.tiktok.com/@a/video/1")),
              "57b. TikTok разрешён")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("https://example.com/video.mp4")),
              "58. Произвольный сайт не передаётся yt-dlp")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("http://127.0.0.1/video")),
              "58a. Loopback запрещён")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("http://10.0.0.1/video")),
              "58b. Частная сеть запрещена")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("http://localhost/video")),
              "58c. localhost запрещён")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("https://youtube.com:8080/watch?v=x")),
              "58d. Нестандартный порт запрещён")
        check(!MediaURLPolicy.isPotentiallyAllowed(httpURL("https://user:pass@youtube.com/watch?v=x")),
              "58e. Userinfo запрещён")

        let resolver = MediaLinkResolver(service: StubMetadataService(metadata: fixtures.landscape))
        if let upgraded = try? resolver.normalize(httpURL("http://www.youtube.com/watch?v=x")) {
            check(upgraded.scheme == "https", "59. HTTP-ссылка платформы повышается до HTTPS")
        } else {
            check(false, "59. Нормализация HTTP не выполнена")
        }
        let explicitHTTPPort = httpURL("http://www.youtube.com:80/watch?v=x")
        let upgraded = try? resolver.normalize(explicitHTTPPort)
        check(upgraded?.scheme == "https" && upgraded?.port == nil, "59a. HTTP с портом 80 повышается до HTTPS")

        var options = MediaDownloadOptions()
        options.videoQualityHeight = 1080
        options.container = .mp4
        guard let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) else {
            check(false, "60. Аргументы: выбор формата не удался")
            return
        }

        let tools = MediaToolPaths(
            ytDlp: URL(fileURLWithPath: "/tmp/yt-dlp"),
            ffmpeg: URL(fileURLWithPath: "/tmp/ffmpeg"),
            ffprobe: URL(fileURLWithPath: "/tmp/ffprobe"),
            quickJS: URL(fileURLWithPath: "/tmp/qjs")
        )
        let workdir = URL(fileURLWithPath: "/tmp/down-done-work")
        let url = httpURL("https://www.youtube.com/watch?v=x")
        let proxyURL = "http://user:password@127.0.0.1:12345"
        let args = YTDLPService.downloadArguments(
            url: url,
            selection: selection,
            options: options,
            tools: tools,
            proxyURL: proxyURL,
            workingDirectory: workdir,
            cookieFile: nil
        )

        var recording = YTDLPDownloadEngine.options(from: ["mediaLiveMinutes": "5"])
        let liveArgs = YTDLPService.downloadArguments(
            url: url, selection: selection, options: recording, tools: tools,
            proxyURL: proxyURL, workingDirectory: workdir, cookieFile: nil, isLive: true
        )
        check(liveArgs.contains("ffmpeg_o:-t 300") && liveArgs.contains("--no-continue") &&
              liveArgs.contains("ffmpeg") && !liveArgs.contains("native"),
              "Live recording uses FFmpeg and the chosen duration")
        var hlsMetadata = fixtures.landscape
        for index in hlsMetadata.formats.indices {
            hlsMetadata.formats[index].isHLS = true
        }
        if let hlsSelection = try? MediaFormatSelector.select(metadata: hlsMetadata, options: options) {
            let hlsArgs = YTDLPService.downloadArguments(
                url: url, selection: hlsSelection, options: recording, tools: tools,
                proxyURL: proxyURL, workingDirectory: workdir, cookieFile: nil, isLive: true
            )
            check(hlsArgs.contains("ffmpeg_i:-live_start_index -2 -dts_delta_threshold 1") &&
                  !liveArgs.contains(where: { $0.contains("live_start_index") }),
                  "Only live HLS recordings start near the HLS edge and adjust timestamps")
        } else {
            check(false, "Live HLS fixture has a downloadable format")
        }
        recording.liveRecordingMinutes = Int.max
        check(recording.boundedLiveMinutes == 30 && YTDLPDownloadEngine.options(from: ["mediaLiveMinutes": "-1"]).boundedLiveMinutes == 30,
              "59b. Незнакомая длительность заменяется безопасным значением")

        check(args.contains("--ignore-config"), "60. Пользовательские конфиги yt-dlp отключены")
        check(args.contains("--no-config-locations"), "60a. Дополнительные конфиги запрещены")
        check(args.contains("--no-plugin-dirs"), "60b. Плагины запрещены")
        check(args.contains("--no-remote-components"), "60c. Удалённые компоненты запрещены")
        check(args.contains("--no-js-runtimes"), "60d. Автопоиск JS runtime отключён")
        if let index = args.firstIndex(of: "--js-runtimes") {
            let value = index + 1 < args.count ? args[index + 1] : ""
            check(value.hasPrefix("quickjs:/tmp/qjs"), "60e. Используется только встроенный QuickJS")
        } else {
            check(false, "60e. QuickJS не передан")
        }
        check(!args.contains("--enable-file-urls"), "61. file:// запрещён")
        check(args.firstIndex(of: "--proxy").flatMap { args.dropFirst($0 + 1).first } == proxyURL
              && args.firstIndex(of: "--geo-verification-proxy")
                .flatMap { args.dropFirst($0 + 1).first } == proxyURL,
              "61d. Сетевые запросы yt-dlp используют локальный прокси")
        check(args.firstIndex(of: "--downloader").flatMap { args.dropFirst($0 + 1).first } == "native",
              "61e. yt-dlp предпочитает собственный сетевой загрузчик")
        check(!args.contains("--cookies-from-browser"), "61a. Cookies браузеров не читаются")
        check(!args.contains("-U") && !args.contains("--update"), "61b. Самообновление в .app запрещено")
        check(!args.contains("--exec") && !args.contains("--config-locations"), "61c. Произвольные команды/конфиги запрещены")
        check(args.count >= 2 && args[args.count - 2] == "--" && args.last == url.absoluteString,
              "62. URL отделён разделителем и передан последним")
        check(args.contains("--ffmpeg-location"), "62a. FFmpeg только из bundle")
        check(args.contains("--merge-output-format") && args.contains("mp4"), "62b. Контейнер MP4 передан")
        check(args.contains("--no-overwrites") && args.contains("--continue"),
              "62c. Защита от перезаписи и докачка включены")
        check(args.contains("--abort-on-unavailable-fragment") && !liveArgs.contains("--abort-on-unavailable-fragment"),
              "62e. VOD downloads abort on unavailable HLS/DASH fragments")
        check(args.contains("--progress-template") && args.contains("--newline"),
              "62d. Структурированный прогресс включён")

        var audio = MediaDownloadOptions()
        audio.mode = .audio
        audio.audioFormat = .mp3
        audio.mp3Bitrate = 192
        if let audioSelection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: audio) {
            let audioArgs = YTDLPService.downloadArguments(
                url: url,
                selection: audioSelection,
                options: audio,
                tools: tools,
                proxyURL: proxyURL,
                workingDirectory: workdir,
                cookieFile: nil
            )
            check(audioArgs.contains("--extract-audio")
                  && audioArgs.contains("mp3")
                  && audioArgs.contains("192K"),
                  "63. MP3 и битрейт переданы FFmpeg через yt-dlp")
        } else {
            check(false, "63. Аудиовыбор не удался")
        }

        for (format, codec) in [(MediaAudioFormat.flac, "flac"), (.wav, "pcm_s16le")] {
            audio.audioFormat = format
            audio.mp3Bitrate = MediaDownloadOptions().mp3Bitrate
            let extensionName = format.rawValue
            guard let selection = try? MediaFormatSelector.select(metadata: fixtures.opusOnly, options: audio) else {
                check(false, "63a. \(format.title) выбрано для исходного Opus")
                continue
            }
            check(selection.expectedExtension == extensionName && selection.requiresAudioConversion,
                  "63a. \(format.title) выбрано для исходного Opus")
            let metadata = YTDLPDownloadEngine.metadataDictionary(options: audio)
            check(YTDLPDownloadEngine.options(from: metadata) == audio && metadata["mediaMp3Bitrate"] == nil,
                  "63b. \(format.title) сохраняется в очереди без MP3-битрейта")

            let args = YTDLPService.downloadArguments(
                url: url, selection: selection, options: audio, tools: tools, proxyURL: proxyURL,
                workingDirectory: workdir, cookieFile: nil
            )
            let option = args.firstIndex(of: "--audio-format").flatMap { args.dropFirst($0 + 1).first }
            check(option == extensionName && args.contains("--extract-audio") && !args.contains("--audio-quality"),
                  "63c. \(format.title) передаётся FFmpeg через yt-dlp")
            if format == .wav {
                check(args.contains("ExtractAudio+ffmpeg_o:-rf64 auto"), "63d. WAV поддерживает файлы больше 4 ГБ")
            }

            let probe = { (codec: String, container: String) in
                ProbedMedia(streams: [
                    ProbedMediaStream(type: "audio", codec: codec, width: nil, height: nil, rotation: 0, isAttachedPicture: false)
                ], formatName: container)
            }
            check((try? MediaFileVerifier.verify(
                probe(codec, extensionName), options: audio, selection: selection, actualExtension: extensionName
            )) != nil, "63e. Контейнер и кодек \(format.title) проходят проверку")
            check((try? MediaFileVerifier.verify(
                probe("aac", extensionName), options: audio, selection: selection, actualExtension: extensionName
            )) == nil && (try? MediaFileVerifier.verify(
                probe(codec, "mp4"), options: audio, selection: selection, actualExtension: extensionName
            )) == nil, "63f. Подмена кодека или контейнера \(format.title) отклоняется")
        }

        let cookieFile = URL(fileURLWithPath: "/tmp/cookies.txt")
        let cookieArgs = YTDLPService.downloadArguments(
            url: url,
            selection: selection,
            options: options,
            tools: tools,
            proxyURL: proxyURL,
            workingDirectory: workdir,
            cookieFile: cookieFile
        )
        check(cookieArgs.contains("--cookies") && cookieArgs.contains(cookieFile.path),
              "64. Cookies передаются только путём к приватному файлу")
        check(!cookieArgs.contains(where: { $0.contains("SID=") }),
              "64a. Содержимое cookies не попадает в аргументы")

        // Каталог компонентов.
        let ids = Set(DependencyCatalog.bundled.map(\.id))
        check(ids.isSuperset(of: [.ytDlp, .ffmpeg, .ffprobe, .quickJS]),
              "65. yt-dlp/FFmpeg/FFprobe/QuickJS зарегистрированы в каталоге")
        check(DependencyCatalog.bundled.allSatisfy { $0.bundledSHA256.count == 64 },
              "65a. Для всех компонентов зафиксирован SHA-256")
        check(DependencyCatalog.bundled.allSatisfy { $0.bundledRelativePath.hasPrefix("Contents/Helpers/") },
              "65b. Компоненты ставятся в Contents/Helpers")
    }

    @MainActor
    private static func verifyMediaProxy(_ check: @MainActor (Bool, String) -> Void) async {
        do {
            let proxy = try await Aria2SafeProxy.start(restrictToStandardPorts: true)
            defer { proxy.stop() }
            let cases = [
                ("http://127.0.0.1/", "502", "HTTP к loopback"),
                ("http://169.254.1.1/", "502", "HTTP к link-local"),
                ("https://[::1]/", "502", "HTTPS CONNECT к IPv6 loopback"),
                ("https://1.1.1.1:8443/", "502", "HTTPS CONNECT на нестандартный порт")
            ]
            for (url, status, label) in cases {
                let result = try await ProcessRunner.shared.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
                    arguments: [
                        "--disable", "--silent", "--output", "/dev/null", "--max-time", "5",
                        "--noproxy", "", "--proxy", proxy.proxyURL,
                        "--write-out", "%{http_code} %{http_connect}", "--", url
                    ],
                    timeout: 6
                )
                let codes = result.stdoutText.split(separator: " ")
                check(!result.timedOut && codes.contains(Substring(status)), "Прокси блокирует \(label)")
            }
            let otherProxy = try await Aria2SafeProxy.start(restrictToStandardPorts: true)
            defer { otherProxy.stop() }
            let curl = URL(fileURLWithPath: "/usr/bin/curl")
            for destination in [proxy.port, otherProxy.port] {
                let curlArgs = [
                    "--disable", "--silent", "--output", "/dev/null", "--max-time", "5",
                    "--noproxy", "", "--proxy", "http://127.0.0.1:\(destination)",
                    "--write-out", "%{http_code}", "--", "http://127.0.0.1/"
                ]
                let result = try await ProcessRunner.shared.run(
                    executableURL: MediaNetworkSandbox.executableURL,
                    arguments: MediaNetworkSandbox.arguments(executable: curl, proxyPort: proxy.port, arguments: curlArgs),
                    timeout: 6
                )
                if destination == proxy.port {
                    check(result.exitCode == 0 && result.stdoutText == "407",
                          "Песочница допускает назначенный прокси, который требует авторизацию")
                } else {
                    check(!result.timedOut && result.exitCode == 7 && result.stdoutText == "000",
                          "Песочница блокирует соединение с другим локальным портом")
                }
            }
        } catch {
            check(false, "Проверка медиапрокси: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func verifyCollections(_ check: @MainActor (Bool, String) -> Void) async {
        let channel = URL(string: "https://www.youtube.com/@test")!
        let page = URL(string: "https://www.pinterest.com/pin/123/")!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DownDone-photos-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let rows: [[String: String]] = (1...51).map { i in
                ["_type": "url", "title": "Item \(i)", "url": "https://www.youtube.com/watch?v=\(i)&tracking=test"]
            }
            let data = try JSONSerialization.data(withJSONObject: ["title": "Channel", "entries": rows])
            guard let first = try MediaCollection.parse(data: data, source: channel, start: 1) else {
                throw MediaError.metadataInvalid
            }
            check(first.items.count == 50 && first.nextIndex == 51 && first.items.last?.pageURL.query == "v=50",
                  "Collection pagination preserves page order and drops tracking")
            check(MediaCollection.listingURL(for: channel).lastPathComponent == "videos", "Channel handle opens its videos")
            let photo = MediaCollectionItem(pageURL: page, title: "Picture", photoIndex: 0)
            let next = MediaCollection(title: "Channel", items: [first.items[0], photo], nextIndex: nil)
            let registry = ProviderRegistry(registerBuiltIns: false)
            registry.register(provider: ProviderRegistry.mediaProvider,
                              resolver: MediaLinkResolver(service: CollectionPages(first: first, next: next)))
            let vm = LinkDownloadViewModel(registry: registry, initialText: channel.absoluteString, cookieStore: FakeCookieStore())
            await vm.resolveCurrentLink()
            vm.selectedMediaIDs.removeAll()
            check(!vm.canDownload && vm.buildDownloadRequests().isEmpty, "Empty collection selection cannot enqueue")
            await vm.loadMoreMedia()
            check(vm.mediaCollection?.items.count == 51 && vm.selectedMediaIDs == [photo.id],
                  "Load more deduplicates overlap and preserves earlier selections")
            vm.destinationDirectory = directory
            guard let request = vm.buildDownloadRequests().first else { throw MediaError.metadataInvalid }
            check(request.sourcePath == page.absoluteString && request.metadata["mediaPhotoIndex"] == "0",
                  "Photo queue entry keeps the page and image index")
            let html = """
            <meta property='og:type' content='pinterestapp:pin'>
            <meta content='https://www.pinterest.com/pin/123/' property='og:url'>
            <meta property='og:title' content='Picture'>
            <meta property='og:image' content='https://i.pinimg.com/sample?x=1&amp;y=2'>
            """
            let post = try PublicPhotoPost.parse(html: html, page: page)
            check(post.images.count == 1 && post.images[0].query == "x=1&y=2", "Public photo HTML preserves URL query")
            check((try? PublicPhotoPost.parse(html: html + "<meta property='og:video' content='video'>", page: page)) == nil,
                  "Video preview cannot be queued as the photo")
            let albumPage = URL(string: "https://www.tiktok.com/@owner/photo/123")!
            let album = """
            <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">
            {"__DEFAULT_SCOPE__":{"webapp.video-detail":{"itemInfo":{"itemStruct":{"id":"123","desc":"Album",
            "imagePost":{"images":[{"imageURL":{"urlList":["https://cdn.example/first.jpg"]}},
            {"imageURL":{"urlList":["https://cdn.example/second.jpg"]}}]}}}}}}
            </script>
            """
            let images = try PublicPhotoPost.parse(html: album, page: albumPage).images
            check(images.map(\.lastPathComponent) == ["first.jpg", "second.jpg"], "Photo album keeps original slide order")
            let instagramHTML = """
            <meta name="medium" content="image"><meta property="og:type" content="article">
            <meta name="twitter:title" content="Account • Instagram photo">
            <meta property="og:url" content="https://www.instagram.com/owner/p/C/">
            <meta property="og:image" content="https://scontent.cdninstagram.com/photo.jpg">
            """
            let instagram = URL(string: "https://www.instagram.com/p/C/")!
            check((try PublicPhotoPost.parse(html: instagramHTML, page: instagram)).images.count == 1,
                  "Instagram photo matches its author-qualified canonical URL")
            check((try? PublicPhotoPost.parse(html: instagramHTML.replacingOccurrences(of: "Instagram photo", with: "Instagram video"), page: instagram)) == nil,
                  "An article sharing a video poster is excluded")
            let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jS1sAAAAASUVORK5CYII=")!
            let job = DownloadJob(request: request)
            let (saved, bytes) = try await PublicPhotoPost.download(page: page, index: 0, job: job) { url, _ in
                url == page ? Data(html.utf8) : png
            }
            let savedBytes = try Data(contentsOf: saved)
            check(saved.pathExtension == "png" && bytes == png.count && savedBytes == png,
                  "Photo download finalizes recognized image bytes with their actual extension")
            let second = try await PublicPhotoPost.download(page: page, index: 0, job: job) { url, _ in
                url == page ? Data(html.utf8) : png
            }
            check(second.0 != saved, "Photo download preserves an existing file when extension changes")
            check(!(try String(decoding: JSONEncoder().encode(job.persisted), as: UTF8.self)).contains("pinimg"),
                  "Signed image URL is absent from saved history")
        } catch { check(false, "Collection integration: \(error)") }
    }

    // MARK: - ViewModel

    @MainActor
    private static func verifyViewModel(
        _ check: @MainActor (Bool, String) -> Void,
        fixtures: Fixtures
    ) async {
        let registry = ProviderRegistry(registerBuiltIns: false)
        let metadata = fixtures.landscape
        let resolver = FakeMediaResolver { url in
            MediaMetadata(
                platform: .youtube,
                title: url.absoluteString.contains("slow") ? "Медленный ответ" : "Тестовое видео",
                author: "Автор",
                duration: 125,
                thumbnailURL: nil,
                webpageURL: url,
                extractorKey: "Youtube",
                formats: metadata.formats
            )
        }
        registry.register(provider: ProviderRegistry.mediaProvider, resolver: resolver)
        let cookies = FakeCookieStore()
        let vm = LinkDownloadViewModel(
            registry: registry,
            initialText: "https://www.youtube.com/watch?v=fast",
            cookieStore: cookies
        )
        await vm.resolveCurrentLink()
        check(vm.phase == .resolved, "66. Видеоссылка распознана до скачивания")
        check(vm.mediaMetadata?.title == "Тестовое видео", "66a. Метаданные загружены")
        check(vm.canDownload, "66b. Кнопка «Скачать» активна после метаданных")
        check(vm.estimatedSizeText != nil, "66c. Размер/оценка показаны")
        check(vm.mediaQualityOptions.contains(where: { $0.height == 1080 }),
              "66d. Качества построены из реальных потоков")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify9a-vm-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        vm.destinationDirectory = directory

        check(vm.buildDownloadRequests().isEmpty == false, "67. Задание создаётся по подтверждению")
        let requests = vm.buildDownloadRequests()
        let request = requests.first
        check(request?.engineID == .ytdlp && request?.providerID == .media, "67a. Движок yt-dlp и провайдер media")
        check(request?.sourcePath == "https://www.youtube.com/watch?v=fast", "67b. Сохранена исходная страница")
        check(request?.destinationURL.pathExtension == "mp4", "67c. Расширение по контейнеру")
        check(request?.destinationURL.lastPathComponent.contains("(2)") == true,
              "67d. Повторное подтверждение не перезаписывает файл")
        if let metadataDict = request?.metadata {
            check(metadataDict["media"] == "true" && metadataDict["mediaMode"] == "video",
                  "68. Параметры формата сохранены в задании")
            check(!metadataDict.values.contains(where: {
                $0.contains("http://") || $0.contains("https://")
                    || $0.lowercased().contains("googlevideo")
                    || $0.lowercased().contains("cookie")
                    || $0.contains("token")
            }), "68a. В истории нет CDN-URL, cookies и токенов")
        } else {
            check(false, "68. Метаданные задания отсутствуют")
        }

        // Переключение на аудио не создаёт отдельного окна и обновляет параметры.
        vm.mediaOptions.mode = .audio
        vm.mediaOptions.audioFormat = .mp3
        vm.mediaOptions.mp3Bitrate = 128
        check(vm.mediaSelection?.expectedExtension == "mp3", "69. Переключение «Аудио» обновляет формат")
        if let audioRequest = vm.buildDownloadRequests().first {
            check(audioRequest.metadata["mediaMode"] == "audio"
                  && audioRequest.metadata["mediaMp3Bitrate"] == "128",
                  "69a. Аудиопараметры попадают в задание")
            check(audioRequest.destinationURL.pathExtension == "mp3", "69b. Аудиофайл MP3")
        } else {
            check(false, "69a. Аудиозадание не создано")
        }

        // Недоступное качество: ошибка, без тихого снижения.
        vm.mediaOptions.mode = .video
        vm.selectQuality(4320)
        check(vm.canDownload == false && vm.mediaSelectionError != nil,
              "70. Недоступное качество блокирует скачивание")
        check(vm.buildDownloadRequests().isEmpty, "70a. Нельзя скачать с ошибкой выбора")
        vm.selectQuality(1080)

        // Ошибка контейнера не показывается как доступная комбинация.
        vm.selectContainer(.webm)
        check(vm.mediaSelection != nil || vm.mediaSelectionError != nil,
              "71. Недоступный контейнер либо исправлен, либо объяснён")

        // Cookies: только по действию, отдельно для платформы.
        let cookieFile = directory.appendingPathComponent("cookies.txt")
        try? Data(("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tabc\n").utf8)
            .write(to: cookieFile)
        vm.importCookies(from: cookieFile)
        check(cookies.values[.youtube] != nil, "72. Cookies сохранены для YouTube")
        check(cookies.values[.tiktok] == nil, "72a. Cookies не передаются другим платформам")
        vm.removeCookies()
        check(cookies.values[.youtube] == nil, "72b. Cookies удаляются по действию")

        // Повреждённый cookies-файл.
        let badFile = directory.appendingPathComponent("bad.txt")
        try? Data("not cookies".utf8).write(to: badFile)
        vm.importCookies(from: badFile)
        check(cookies.values[.youtube] == nil, "72c. Невалидный cookies-файл не сохраняется")

        // Устаревший resolver не перетирает новый результат.
        let slow = LinkDownloadViewModel(
            registry: registry,
            initialText: "https://www.youtube.com/watch?v=slow",
            cookieStore: cookies
        )
        let slowTask = Task { await slow.resolveCurrentLink() }
        try? await Task.sleep(for: .milliseconds(60))
        slow.linkText = "https://www.youtube.com/watch?v=fast"
        await slow.resolveCurrentLink()
        await slowTask.value
        check(slow.mediaMetadata?.title == "Тестовое видео",
              "73. Устаревший результат resolver не подменяет новый")
        check(slow.mediaMetadata?.webpageURL.absoluteString.contains("fast") == true,
              "73a. Осталась актуальная ссылка")

        // ⌘L/меню: существующий контракт AppModel.openLinkSheet проверяется
        // отдельно verify-8; здесь — что окно не создаёт загрузку само.
        let idle = LinkDownloadViewModel(registry: registry, cookieStore: cookies)
        check(idle.buildDownloadRequests().isEmpty, "74. Без подтверждения заданий нет")
    }

    // MARK: - History

    @MainActor
    private static func verifyHistory(
        _ check: @MainActor (Bool, String) -> Void,
        fixtures: Fixtures
    ) {
        var options = MediaDownloadOptions()
        options.videoQualityHeight = 1080
        guard let selection = try? MediaFormatSelector.select(metadata: fixtures.landscape, options: options) else {
            check(false, "75. История: выбор формата")
            return
        }
        var metadata = YTDLPDownloadEngine.metadataDictionary(options: options)
        metadata["platform"] = "youtube"

        let request = DownloadRequest(
            accountID: "media",
            remoteName: "",
            providerID: .media,
            engineID: .ytdlp,
            resourceType: .video,
            sourcePath: "https://www.youtube.com/watch?v=test123",
            name: "Тестовое видео",
            isDirectory: false,
            expectedSize: selection.estimatedSize,
            destinationURL: URL(fileURLWithPath: "/tmp/Тестовое видео.mp4"),
            allowOverwrite: false,
            metadata: metadata
        )
        let job = DownloadJob(request: request)
        check(job.engineID == .ytdlp, "75. Задание истории использует yt-dlp")
        check(job.accountDisplayName == "Media", "75a. Отображается как медиа")

        let retry = DownloadRequest(job: job)
        check(retry.engineID == .ytdlp
              && retry.sourcePath == request.sourcePath
              && retry.metadata == request.metadata,
              "75b. Повтор сохраняет ссылку, движок и параметры формата")
        let restoredOptions = YTDLPDownloadEngine.options(from: metadata)
        check(restoredOptions == options, "75c. Параметры задания декодируются для повтора")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(job.persisted) else {
            check(false, "76. История не закодирована")
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let persisted = try? decoder.decode(PersistedDownloadJob.self, from: data) {
            let restored = DownloadJob(persisted: persisted)
            check(restored.engineID == .ytdlp && restored.providerID == .media,
                  "76. История переживает round-trip")
            check(restored.metadata["mediaMode"] == "video", "76a. Параметры формата сохранены")
            check(!restored.metadata.values.contains(where: { $0.contains("http") }),
                  "76b. В истории нет временных URL")
        } else {
            check(false, "76. История не декодирована")
        }

        // Обратная совместимость: запись без engineID для медиа получает yt-dlp.
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","accountID":"media","providerID":"media","sourcePath":"https://www.youtube.com/watch?v=x","name":"Old","isDirectory":false,"localPath":"/tmp/old.mp4","status":"completed"}
        """
        if let legacy = try? decoder.decode(PersistedDownloadJob.self, from: Data(legacyJSON.utf8)) {
            check(legacy.engineID == .ytdlp, "77. Старая запись медиа получает yt-dlp fallback")
        } else {
            check(false, "77. Старая запись не декодирована")
        }
    }

    // MARK: - Cloud initial load

    @MainActor
    private static func verifyCloudInitialLoad(_ check: @MainActor (Bool, String) -> Void) async {
        let registry = ProviderRegistry(registerBuiltIns: false)
        registry.register(provider: ProviderRegistry.dropboxProvider, resolver: nil)

        let adapter = FakeStorageAdapter(providerID: .dropbox)
        registry.registerBrowserAdapter(for: .dropbox) { adapter }

        let connection = StorageConnection(
            id: UUID(),
            providerID: .dropbox,
            displayName: "Новый Dropbox",
            remoteName: "DBX_new",
            type: .appAccount,
            configurationIdentifier: "app:test",
            createdAt: Date()
        )

        let browser = StorageBrowserViewModel(registry: registry)
        browser.selectConnection(connection)
        await browser.reloadAfterAccountChange()
        check(adapter.listCalls == 1, "78. Новый аккаунт загружает корень сразу")
        check(browser.items.map(\.name) == ["Файл 1"], "78a. Содержимое появилось без «Обновить»")
        check(browser.loadedOnce && browser.errorMessage == nil, "78b. Состояние загрузки корректно")

        // Первая попытка падает (гонка credential/сети) — одна авто-повторная.
        let retryAdapter = FakeStorageAdapter(providerID: .dropbox)
        retryAdapter.failuresRemaining = 1
        let retryRegistry = ProviderRegistry(registerBuiltIns: false)
        retryRegistry.register(provider: ProviderRegistry.dropboxProvider, resolver: nil)
        retryRegistry.registerBrowserAdapter(for: .dropbox) { retryAdapter }
        let retryBrowser = StorageBrowserViewModel(registry: retryRegistry)
        retryBrowser.selectConnection(connection)
        await retryBrowser.loadInitial()
        check(retryAdapter.listCalls == 2, "79. Первоначальная ошибка повторяется автоматически")
        check(!retryBrowser.items.isEmpty && retryBrowser.errorMessage == nil,
              "79a. Повторная попытка показывает содержимое без ручного обновления")

        // Повторный selectConnection того же id не отменяет in-flight загрузку.
        let slowAdapter = FakeStorageAdapter(providerID: .dropbox)
        slowAdapter.delayMilliseconds = 120
        let slowRegistry = ProviderRegistry(registerBuiltIns: false)
        slowRegistry.register(provider: ProviderRegistry.dropboxProvider, resolver: nil)
        slowRegistry.registerBrowserAdapter(for: .dropbox) { slowAdapter }
        let slowBrowser = StorageBrowserViewModel(registry: slowRegistry)
        slowBrowser.selectConnection(connection)
        let task = Task { await slowBrowser.loadInitial() }
        try? await Task.sleep(for: .milliseconds(30))
        slowBrowser.selectConnection(connection)
        await task.value
        check(!slowBrowser.items.isEmpty, "80. Повторный выбор того же аккаунта не теряет загрузку")

        // Переподключение выбранного аккаунта: принудительное обновление.
        adapter.phase = 2
        await browser.reloadAfterAccountChange()
        check(browser.items.map(\.name) == ["Файл 2"], "81. Переподключение обновляет содержимое")
        check(browser.loadedOnce, "81a. Признак загрузки сохраняется")

        // Невыбранный аккаунт инвалидируется без сетевого запроса.
        let callsBefore = adapter.listCalls
        browser.invalidateLoadedState()
        check(adapter.listCalls == callsBefore, "82. Инвалидирование без запроса не грузит все аккаунты")
        check(!browser.loadedOnce && browser.items.isEmpty, "82a. Следующее открытие загрузит свежие данные")
    }

    // MARK: - Components

    @MainActor
    private static func verifyYTDLPReleaseSignature(_ check: @MainActor (Bool, String) -> Void) {
        let fixture = URL(fileURLWithPath: "Tools/Fixtures/yt-dlp-2026.11.23", isDirectory: true)
        do {
            let checksums = try Data(contentsOf: fixture.appendingPathComponent("SHA2-256SUMS"))
            let signature = try Data(contentsOf: fixture.appendingPathComponent("SHA2-256SUMS.sig"))
            let digest = YTDLPReleaseSignature.verifiedDigest(checksums: checksums, signature: signature)
            check(digest == "57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb",
                  "Подписанный список содержит SHA-256 официального yt-dlp_macos")

            var changedChecksums = checksums
            changedChecksums[0] ^= 1
            check(YTDLPReleaseSignature.verifiedDigest(checksums: changedChecksums, signature: signature) == nil,
                  "Изменённый список контрольных сумм отклоняется")

            var changedSignature = signature
            changedSignature[changedSignature.count - 1] ^= 1
            check(YTDLPReleaseSignature.verifiedDigest(checksums: checksums, signature: changedSignature) == nil
                  && YTDLPReleaseSignature.verifiedDigest(checksums: checksums, signature: signature.dropLast()) == nil,
                  "Неверная или усечённая подпись отклоняется")

            check(MediaComponentUpdater.isReleaseVersion("2026.11.23.1")
                  && !MediaComponentUpdater.isReleaseVersion("../2026.11.23")
                  && !MediaComponentUpdater.isReleaseVersion("2026.11.23-nightly"),
                  "Принимаются только стабильные теги yt-dlp")
        } catch {
            check(false, "Проверка подписи релиза yt-dlp: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func verifyComponents(_ check: @MainActor (Bool, String) -> Void) async {
        let components: [(DependencyDescriptor, String, String)] = [
            (DependencyCatalog.ytDlpDescriptor, "Vendor/Binaries/yt-dlp", "2026.11.23"),
            (DependencyCatalog.ffmpegDescriptor, "Vendor/Binaries/ffmpeg", "ffmpeg version"),
            (DependencyCatalog.ffprobeDescriptor, "Vendor/Binaries/ffprobe", "ffprobe version"),
            (DependencyCatalog.quickJSDescriptor, "Vendor/Binaries/qjs", "QuickJS")
        ]

        for (descriptor, path, needle) in components {
            let url = URL(fileURLWithPath: path)
            let exists = FileManager.default.isExecutableFile(atPath: path)
            check(exists, "\(descriptor.displayName): файл исполняется")
            guard exists else { continue }

            let hash = await DependencyManager.sha256Hex(ofFileAt: url)
            check(hash == descriptor.bundledSHA256,
                        "\(descriptor.displayName): SHA-256 совпал с каталогом")

            let architectures = MachOArchitecture.architectures(ofFileAt: url)
            check(architectures.contains("arm64"),
                        "\(descriptor.displayName): содержит arm64 (\(architectures.joined(separator: ",")))")

            do {
                let result = try await ProcessRunner.shared.run(
                    executableURL: url,
                    arguments: descriptor.versionArguments,
                    timeout: 30,
                    environment: [
                        "PATH": "/usr/bin:/bin",
                        "HOME": FileManager.default.temporaryDirectory.path
                    ]
                )
                check(result.exitCode == 0, "\(descriptor.displayName): запуск без Homebrew")
                let text = result.stdoutText + result.stderrText
                check(text.lowercased().contains(needle.lowercased()),
                            "\(descriptor.displayName): версия/подпись в выводе")
                if descriptor.id == .ytDlp {
                    check(result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "2026.11.23",
                                "yt-dlp: версия 2026.11.23")
                }
            } catch {
                check(false, "\(descriptor.displayName): не запустился (\(error))")
            }

            if descriptor.id != .ffprobe {
                do {
                    let linked = try await ProcessRunner.shared.run(
                        executableURL: URL(fileURLWithPath: "/usr/bin/otool"),
                        arguments: ["-L", path],
                        timeout: 20
                    )
                    check(!linked.stdoutText.contains("/opt/homebrew"),
                                "\(descriptor.displayName): нет ссылок на Homebrew")
                } catch {
                    // otool недоступен — не считаем это ошибкой компонента.
                }
            }
        }

        check(DependencyCatalog.bundled.count >= 6, "Каталог содержит все шесть компонентов")
        check(DownloadEngineKind.ytdlp.title.contains("yt-dlp"), "Движок yt-dlp зарегистрирован в модели")
        check(YTDLPService.metadataOutputLimit <= 32 * 1024 * 1024,
              "Ограничение вывода метаданных задано")
        check(YTDLPService.downloadOutputLimit <= 64 * 1024 * 1024,
              "Ограничение вывода скачивания задано")
    }
}

// MARK: - Test doubles

private func childPIDs(of pid: pid_t) -> [pid_t] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    size += 32 * MemoryLayout<kinfo_proc>.size
    var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.size)
    guard sysctl(&mib, 4, &processes, &size, nil, 0) == 0 else { return [] }
    let count = min(size / MemoryLayout<kinfo_proc>.size, processes.count)
    return processes.prefix(count).filter { $0.kp_eproc.e_ppid == pid }.map { $0.kp_proc.p_pid }
}

private struct StubMetadataService: MediaMetadataProviding {
    let metadata: MediaMetadata
    func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata {
        metadata
    }
}

private struct FakeMediaResolver: LinkResolver {
    let providerID: ProviderID = .media
    let make: @Sendable (URL) -> MediaMetadata

    init(make: @escaping @Sendable (URL) -> MediaMetadata) {
        self.make = make
    }

    func canResolve(_ url: URL) -> Bool {
        MediaPlatform.detect(from: url) != nil
    }

    func normalize(_ url: URL) throws -> URL { url }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        if url.absoluteString.contains("slow") {
            try? await Task.sleep(for: .milliseconds(300))
        }
        let metadata = make(url)
        let selection = try? MediaFormatSelector.select(
            metadata: metadata,
            options: MediaDownloadOptions()
        )
        return ResolvedLink(
            providerID: .media,
            originalURL: url,
            normalizedURL: url,
            resourceType: .video,
            name: metadata.title,
            size: selection?.estimatedSize,
            metadata: ["media": "true", "platform": metadata.platform.rawValue],
            availableActions: [.download],
            payload: ["kind": "media"],
            mediaMetadata: metadata
        )
    }
}

private final class FakeCookieStore: MediaCookieStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [MediaPlatform: String] = [:]

    func hasCookies(for platform: MediaPlatform) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values[platform]?.isEmpty == false
    }

    func save(cookies: String, for platform: MediaPlatform) throws {
        _ = try MediaCookieStore.validate(cookies)
        lock.lock(); values[platform] = cookies; lock.unlock()
    }

    func delete(for platform: MediaPlatform) throws {
        lock.lock(); values.removeValue(forKey: platform); lock.unlock()
    }
}

@MainActor
private final class FakeStorageAdapter: StorageBrowserAdapter {
    let providerID: ProviderID
    private(set) var listCalls = 0
    var failuresRemaining = 0
    var delayMilliseconds = 0
    var phase = 1

    init(providerID: ProviderID) {
        self.providerID = providerID
    }

    func list(connection: StorageConnection, path: String) async throws -> [StorageItem] {
        listCalls += 1
        if delayMilliseconds > 0 {
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
        }
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw TestError.transient
        }
        let name = "Файл \(phase)"
        return [
            StorageItem(
                id: "\(connection.id.uuidString):\(name)",
                name: name,
                path: name,
                parentPath: path,
                type: .file,
                size: 1024,
                modified: nil,
                providerID: providerID,
                connectionID: connection.id,
                accountID: connection.configurationIdentifier,
                remoteName: connection.remoteName ?? ""
            )
        ]
    }

    private enum TestError: Error {
        case transient
    }
}

private struct CollectionPages: MediaMetadataProviding {
    let first: MediaCollection
    let next: MediaCollection

    func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata { throw MediaError.noMedia }

    func analysis(for url: URL, platform: MediaPlatform, start: Int) async throws -> MediaAnalysis {
        .collection(start == 1 ? first : next)
    }
}
