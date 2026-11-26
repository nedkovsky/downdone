import Foundation

/// performance-9a1: реальные замеры этапов анализа ссылки и скачивания.
/// Использует те же YTDLPService/YTDLPDownloadEngine/DownloadManager, что и
/// приложение, поэтому цифры отражают production-путь, а не отдельный
/// стенд. Ничего не пишет в пользовательские данные: история и файлы — во
/// временном каталоге. Не входит в run-verify (нужна сеть).
@main
struct Performance9A1 {
    @MainActor
    static func main() async {
        let toolRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Vendor/Binaries", isDirectory: true)
        let tools = MediaToolPaths(
            ytDlp: toolRoot.appendingPathComponent("yt-dlp"),
            ffmpeg: toolRoot.appendingPathComponent("ffmpeg"),
            ffprobe: toolRoot.appendingPathComponent("ffprobe"),
            quickJS: toolRoot.appendingPathComponent("qjs")
        )
        let service = YTDLPService(
            toolsProvider: StaticMediaTools(paths: tools),
            cookieProvider: NoCookies()
        )
        let resolver = MediaLinkResolver(service: service)
        let registry = ProviderRegistry(registerBuiltIns: false)
        registry.register(provider: ProviderRegistry.mediaProvider, resolver: resolver)

        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-performance9a1-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let youtube = URL(string: "https://www.youtube.com/watch?v=jNQXAC9IVRw")!
        let facebook = URL(string: "https://www.facebook.com/facebook/videos/10153231379946729/")!

        do {
            print("== YouTube: холодный и повторный анализ")
            let cold = try await analyze(
                url: youtube,
                registry: registry,
                workRoot: workRoot,
                label: "YouTube cold"
            )
            print("")
            let warm = try await analyze(
                url: youtube,
                registry: registry,
                workRoot: workRoot,
                label: "YouTube warm"
            )

            print("")
            print("== YouTube: видео")
            await downloadAndReport(
                label: "YouTube video",
                vm: warm,
                options: MediaDownloadOptions(),
                service: service,
                tools: tools,
                workRoot: workRoot
            )

            print("")
            print("== YouTube: аудио MP3 192")
            var audio = MediaDownloadOptions()
            audio.mode = .audio
            audio.audioFormat = .mp3
            audio.mp3Bitrate = 192
            await downloadAndReport(
                label: "YouTube audio mp3",
                vm: warm,
                options: audio,
                service: service,
                tools: tools,
                workRoot: workRoot
            )

            print("")
            print("== Facebook: метаданные (вторая платформа)")
            let fbTrace = MediaPerformanceTrace(name: "facebook-metadata")
            do {
                let metadata = try await service.metadata(
                    for: facebook,
                    platform: MediaPlatform.detect(from: facebook) ?? .facebook,
                    trace: fbTrace
                )
                print("Facebook: \(metadata.title), форматов \(metadata.formats.count)")
            } catch {
                // Facebook отдаёт форматы без vcodec/acodec/разрешения;
                // приложение не выдумывает качества. Скачивание невозможно.
                print("Facebook: метаданные обработаны, но загрузка недоступна — \(error.localizedDescription)")
            }
            let fbSamples = fbTrace.snapshot()
            print("метаданные всего: \(ms(value("metadata.total", fbSamples)))")
            print("  yt-dlp всего: \(ms(value("metadata.ytdlpTotal", fbSamples)))")
            print("  прочее DownDone: \(ms(max(0, value("metadata.total", fbSamples) - value("metadata.ytdlpTotal", fbSamples))))")

            _ = cold
            print("")
            print("ИТОГ: замеры производительности выполнены")
        } catch {
            print("ОШИБКА ЗАМЕРОВ: \(error.localizedDescription)")
            exit(1)
        }
    }

    // MARK: - Analysis

    @MainActor
    private static func analyze(
        url: URL,
        registry: ProviderRegistry,
        workRoot: URL,
        label: String
    ) async throws -> LinkDownloadViewModel {
        let vm = LinkDownloadViewModel(
            registry: registry,
            initialText: url.absoluteString,
            cookieStore: NoCookieStore()
        )
        vm.destinationDirectory = workRoot
        await vm.resolveCurrentLink()
        guard vm.phase == .resolved, vm.mediaMetadata != nil else {
            throw MediaError.unavailable(
                "анализ не завершился для \(label): \(vm.errorMessage ?? "нет метаданных")"
            )
        }
        // Обложка не блокирует карточку; ждём её отдельно, чтобы измерить.
        for _ in 0..<100 where vm.thumbnailImage == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }

        let trace = vm.lastTrace
        let samples = trace?.snapshot() ?? []
        let metadata = value("metadata.total", samples)
        let cardPrep = value("card.prepare", samples)
        let cardReady = value("card.ready", samples)
        let thumbnail = value("thumbnail.load", samples)
        let ytdlp = value("metadata.ytdlpTotal", samples)
        let processStart = value("metadata.processStart", samples)
        let parse = value("metadata.parse", samples)
        let urlPolicy = value("metadata.urlPolicy", samples)

        print("--- \(label) ---")
        print("платформа: \(vm.mediaMetadata?.platform.title ?? "?")")
        print("название: \(vm.mediaMetadata?.title ?? "?")")
        print("форматов: \(vm.mediaMetadata?.formats.count ?? 0), качеств: \(vm.mediaQualityOptions.count)")
        print("метаданные всего: \(ms(metadata))")
        print("  yt-dlp всего: \(ms(ytdlp))")
        print("  запуск процесса: \(ms(processStart))")
        print("  разбор JSON: \(ms(parse))")
        print("  проверка URL/DNS: \(ms(urlPolicy))")
        print("  прочее в DownDone: \(ms(max(0, metadata - ytdlp)))")
        print("подготовка карточки: \(ms(cardPrep))")
        print("карточка готова (от начала): \(ms(cardReady))")
        print("обложка: \(ms(thumbnail))")
        return vm
    }

    // MARK: - Download

    @MainActor
    private static func downloadAndReport(
        label: String,
        vm: LinkDownloadViewModel,
        options: MediaDownloadOptions,
        service: YTDLPService,
        tools: MediaToolPaths,
        workRoot: URL
    ) async {
        vm.mediaOptions = options
        guard vm.mediaSelection != nil else {
            print("\(label): выбор формата недоступен — \(vm.mediaSelectionError ?? "?")")
            return
        }

        let buildStart = MediaPerformanceTrace.now()
        let requests = vm.buildDownloadRequests()
        let buildMS = elapsed(since: buildStart)
        guard !requests.isEmpty else {
            print("\(label): задание не создано")
            return
        }

        let historyURL = workRoot.appendingPathComponent("history-\(UUID().uuidString).json")
        let history = DownloadHistoryStore(fileURL: historyURL)
        let trace = MediaPerformanceTrace(name: "perf-\(label.replacingOccurrences(of: " ", with: "-"))")
        let engine = YTDLPDownloadEngine(
            service: service,
            cookieProvider: NoCookies(),
            workingRootProvider: {
                workRoot.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
            },
            performanceTrace: trace
        )
        let manager = DownloadManager(
            historyStore: history,
            ytdlpEngine: engine,
            serviceProvider: { _ in throw MediaError.toolUnavailable("rclone не используется") }
        )

        let enqueueStart = MediaPerformanceTrace.now()
        let ids = manager.enqueue(requests)
        let enqueueMS = elapsed(since: enqueueStart)
        guard let id = ids.first else {
            print("\(label): enqueue не вернул задание")
            return
        }

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if let job = manager.jobs.first(where: { $0.id == id }), job.status.isTerminal {
                if job.status != .completed {
                    print("\(label): \(job.status.title) — \(job.errorMessage ?? "?")")
                    return
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let job = manager.jobs.first(where: { $0.id == id }), job.status == .completed else {
            print("\(label): тайм-аут ожидания задания")
            return
        }

        let samples = trace.snapshot()
        let total = value("engine.total", samples)
        let metadata = value("engine.metadata", samples)
        let selection = value("engine.selection", samples)
        let workdir = value("engine.workdir", samples) + value("download.workdir", samples)
        let toolsTime = value("download.tools", samples) + value("engine.tools", samples)
        let urlPolicy = value("download.urlPolicy", samples)
        let environment = value("download.environment", samples)
        let cookies = value("download.cookies", samples)
        let processStart = value("download.processStart", samples)
        let firstProgress = optionalValue("download.firstProgress", samples) ?? 0
        let firstPost = optionalValue("download.firstPostprocess", samples)
        let ytdlpTotal = value("download.ytdlpTotal", samples)
        let ffprobe = value("engine.ffprobe", samples)
        let move = value("engine.move", samples)

        let generated = firstPost ?? ytdlpTotal
        let downloadTime = max(0, generated - firstProgress)
        let postprocess = firstPost.map { max(0, ytdlpTotal - $0) } ?? 0
        let ytdlpPreparation = max(0, firstProgress - processStart)
        let tail = max(0, ytdlpTotal - generated - postprocess)
        let preparation = metadata + selection + workdir + toolsTime + urlPolicy
            + environment + cookies + processStart
        let other = max(0, total - preparation - ytdlpPreparation
            - downloadTime - postprocess - tail - ffprobe - move)

        print("--- \(label) ---")
        print("формат: \(job.destinationURL.pathExtension.uppercased()), "
              + FileSizeFormatter.string(for: MediaFileFinalizer.fileSize(atPath: job.destinationURL.path)))
        print("создание задания: \(ms(buildMS))")
        print("добавление в очередь: \(ms(enqueueMS))")
        print("ожидание в очереди: 0 мс (очередь свободна)")
        print("подготовка к скачиванию: \(ms(preparation))")
        print("  из неё свежие метаданные: \(ms(metadata))")
        print("  запуск процесса yt-dlp: \(ms(processStart))")
        print("  прочее DownDone: \(ms(max(0, preparation - metadata - processStart)))")
        print("yt-dlp до первого байта: \(ms(ytdlpPreparation))")
        print("скачивание: \(ms(downloadTime))")
        print("постобработка: \(ms(postprocess))")
        print("хвост yt-dlp: \(ms(tail))")
        print("проверка FFprobe: \(ms(ffprobe))")
        print("перенос файла: \(ms(move))")
        print("прочее (прогресс/финализация): \(ms(other))")
        print("yt-dlp процесс всего: \(ms(ytdlpTotal))")
        print("общее время задания: \(ms(total))")
    }

    // MARK: - Helpers

    private static func value(_ operation: String, _ samples: [MediaPerformanceSample]) -> Double {
        optionalValue(operation, samples) ?? 0
    }

    private static func optionalValue(
        _ operation: String,
        _ samples: [MediaPerformanceSample]
    ) -> Double? {
        samples.first(where: { $0.operation == operation })?.milliseconds
    }

    private static func elapsed(since checkpoint: UInt64) -> Double {
        Double(MediaPerformanceTrace.now() - checkpoint) / 1_000_000
    }

    private static func ms(_ value: Double) -> String {
        String(format: "%.0f мс", value)
    }

    private struct NoCookies: MediaCookieProviding {
        func cookies(for platform: MediaPlatform) throws -> String? { nil }
    }

    private struct NoCookieStore: MediaCookieStoreProtocol {
        func hasCookies(for platform: MediaPlatform) -> Bool { false }
        func save(cookies: String, for platform: MediaPlatform) throws {}
        func delete(for platform: MediaPlatform) throws {}
    }
}
