import Foundation

/// performance-9a2: реальные замеры короткоживущего кеша метаданных,
/// TTL/cache miss, fallback по недоступному format ID и ограниченного
/// режима Facebook. Использует production-сервисы DownDone; история и
/// файлы — во временном каталоге. Не входит в run-verify.
@main
struct Performance9A2 {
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
        let cache = MediaMetadataCache(
            ttl: MediaMetadataCache.defaultTTL,
            maxEntries: MediaMetadataCache.defaultMaxEntries,
            maxTotalFormats: MediaMetadataCache.defaultMaxTotalFormats
        )
        let resolver = MediaLinkResolver(service: service, cache: cache)
        let registry = ProviderRegistry(registerBuiltIns: false)
        registry.register(provider: ProviderRegistry.mediaProvider, resolver: resolver)

        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-performance9a2-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let youtube = URL(string: "https://www.youtube.com/watch?v=jNQXAC9IVRw")!
        let facebook = URL(string: "https://www.facebook.com/facebook/videos/10153231379946729/")!
        var rows: [Metrics] = []

        do {
            print("== YouTube: анализ и немедленный cache hit")
            let vm = try await analyze(
                url: youtube,
                registry: registry,
                workRoot: workRoot,
                label: "YouTube analysis"
            )
            guard let sourceURL = vm.mediaMetadata?.webpageURL else {
                throw MediaError.unavailable("нет webpageURL")
            }

            // Три сопоставимых немедленных запуска, пока TTL 60 с не истёк.
            for index in 1...3 {
                if let metrics = await downloadAndReport(
                    label: "cache-hit-\(index)",
                    vm: vm,
                    options: MediaDownloadOptions(),
                    service: service,
                    tools: tools,
                    workRoot: workRoot,
                    cache: cache
                ) {
                    rows.append(metrics)
                }
            }

            print("")
            print("== YouTube: после истечения TTL 60 с")
            try? await Task.sleep(for: .seconds(62))
            if let metrics = await downloadAndReport(
                label: "ttl-miss",
                vm: vm,
                options: MediaDownloadOptions(),
                service: service,
                tools: tools,
                workRoot: workRoot,
                cache: cache
            ) {
                rows.append(metrics)
            }

            print("")
            print("== YouTube: запуск без сохранённых метаданных")
            cache.invalidateAll()
            if let metrics = await downloadAndReport(
                label: "no-cache",
                vm: vm,
                options: MediaDownloadOptions(),
                service: service,
                tools: tools,
                workRoot: workRoot,
                cache: cache
            ) {
                rows.append(metrics)
            }

            print("")
            print("== YouTube: fallback при недоступном format ID (тестовый снимок)")
            if let metadata = vm.mediaMetadata,
               let fake = makeFakeMetadata(metadata) {
                cache.store(
                    fake,
                    url: sourceURL,
                    platform: .youtube,
                    authContext: service.metadataCacheContext(for: .youtube)
                )
                if let metrics = await downloadAndReport(
                    label: "fallback",
                    vm: vm,
                    options: MediaDownloadOptions(),
                    service: service,
                    tools: tools,
                    workRoot: workRoot,
                    cache: cache,
                    expectFallback: true
                ) {
                    rows.append(metrics)
                }
            }

            print("")
            print("== Facebook: ограниченный режим (неполные метаданные)")
            do {
                let fb = try await analyze(
                    url: facebook,
                    registry: registry,
                    workRoot: workRoot,
                    label: "Facebook analysis"
                )
                if let metrics = await downloadAndReport(
                    label: "facebook-limited",
                    vm: fb,
                    options: MediaDownloadOptions(),
                    service: service,
                    tools: tools,
                    workRoot: workRoot,
                    cache: cache
                ) {
                    rows.append(metrics)
                }
            } catch {
                print("Facebook недоступен для замера: \(error.localizedDescription)")
            }

            print("")
            print("================================================================")
            print("СВОДКА (мс; cache hit/miss)")
            print("================================================================")
            print("сценарий | cache | metadata | prep | firstByte | download | post | ffprobe | total | extractions")
            for row in rows {
                print("\(row.label) | \(row.cacheStatus) | \(Int(row.metadata)) | \(Int(row.preparation)) | \(Int(row.firstByte)) | \(Int(row.download)) | \(Int(row.postprocess)) | \(Int(row.ffprobe)) | \(Int(row.total)) | \(row.extractions)")
            }
            print("")
            print("ИТОГ: замеры 9A.2 выполнены")
        } catch {
            print("ОШИБКА ЗАМЕРОВ 9A.2: \(error.localizedDescription)")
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
                "анализ не завершился: \(vm.errorMessage ?? "нет метаданных")"
            )
        }
        for _ in 0..<100 where vm.thumbnailImage == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let samples = vm.lastTrace?.snapshot() ?? []
        let metadata = value("metadata.total", samples)
        let thumbnail = value("thumbnail.load", samples)
        print("--- \(label) ---")
        print("платформа: \(vm.mediaMetadata?.platform.title ?? "?")")
        print("название: \(vm.mediaMetadata?.title ?? "?")")
        print("форматов: \(vm.mediaMetadata?.formats.count ?? 0), качеств: \(vm.mediaQualityOptions.count)")
        print("метаданные: \(Int(metadata)) мс, обложка: \(Int(thumbnail)) мс")
        print("качества: \(vm.mediaQualityOptions.map(\.title).joined(separator: "; "))")
        return vm
    }

    // MARK: - Download

    private struct Metrics {
        let label: String
        let cacheStatus: String
        let metadata: Double
        let preparation: Double
        let firstByte: Double
        let download: Double
        let postprocess: Double
        let ffprobe: Double
        let total: Double
        let extractions: String
    }

    @MainActor
    private static func downloadAndReport(
        label: String,
        vm: LinkDownloadViewModel,
        options: MediaDownloadOptions,
        service: YTDLPService,
        tools: MediaToolPaths,
        workRoot: URL,
        cache: MediaMetadataCache,
        expectFallback: Bool = false
    ) async -> Metrics? {
        vm.mediaOptions = options
        guard vm.mediaSelection != nil else {
            print("\(label): выбор формата недоступен — \(vm.mediaSelectionError ?? "?")")
            return nil
        }
        let requests = vm.buildDownloadRequests()
        guard let request = requests.first else {
            print("\(label): задание не создано")
            return nil
        }

        let history = DownloadHistoryStore(
            fileURL: workRoot.appendingPathComponent("history-\(UUID().uuidString).json")
        )
        let trace = MediaPerformanceTrace(name: "perf9a2-\(label)")
        let engine = YTDLPDownloadEngine(
            service: service,
            cookieProvider: NoCookies(),
            workingRootProvider: {
                workRoot.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
            },
            performanceTrace: trace,
            cache: cache
        )
        let manager = DownloadManager(
            historyStore: history,
            ytdlpEngine: engine,
            serviceProvider: { _ in throw MediaError.toolUnavailable("rclone не используется") }
        )
        let ids = manager.enqueue([request])
        guard let id = ids.first else {
            print("\(label): enqueue не вернул задание")
            return nil
        }

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if let job = manager.jobs.first(where: { $0.id == id }), job.status.isTerminal {
                if job.status != .completed {
                    print("\(label): \(job.status.title) — \(job.errorMessage ?? "?")")
                    return nil
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let job = manager.jobs.first(where: { $0.id == id }), job.status == .completed else {
            print("\(label): тайм-аут ожидания")
            return nil
        }

        let actualFile = findOutputFile(
            base: job.destinationURL.deletingPathExtension().lastPathComponent,
            in: workRoot
        )
        let samples = trace.snapshot()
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
        let total = value("engine.total", samples)
        let cacheHit = samples.contains(where: { $0.operation == "engine.cacheHit" })
        let cacheMiss = samples.contains(where: { $0.operation == "engine.cacheMiss" })
        let fallback = samples.contains(where: { $0.operation == "engine.fallbackMetadata" })
        let generated = firstPost ?? ytdlpTotal
        let download = max(0, generated - firstProgress)
        let postprocess = firstPost.map { max(0, ytdlpTotal - $0) } ?? 0
        let ytdlpPreparation = max(0, firstProgress - processStart)
        let preparation = metadata + selection + workdir + toolsTime + urlPolicy
            + environment + cookies + processStart
        let firstByte = preparation + ytdlpPreparation
        let extractions: String
        if fallback {
            extractions = "4 (анализ + download + fallback + повтор)"
        } else if cacheHit {
            extractions = "2 (анализ + download)"
        } else {
            extractions = "3 (анализ + движок + download)"
        }

        print("")
        print("--- \(label) ---")
        print("cache: \(cacheHit ? "hit" : (cacheMiss ? "miss" : "?"))\(fallback ? " + fallback" : "")")
        print("файл: \((actualFile ?? job.destinationURL).lastPathComponent), "
              + FileSizeFormatter.string(for: actualFile.map {
                  MediaFileFinalizer.fileSize(atPath: $0.path)
              } ?? 0))
        print("свежие метаданные: \(Int(metadata)) мс")
        print("подготовка к скачиванию: \(Int(preparation)) мс")
        print("до первого байта от запуска задания: \(Int(firstByte)) мс")
        print("скачивание: \(Int(download)) мс")
        print("постобработка: \(Int(postprocess)) мс")
        print("FFprobe: \(Int(ffprobe)) мс")
        print("перенос: \(Int(move)) мс")
        print("общее: \(Int(total)) мс")
        print("извлечений метаданных: \(extractions)")

        if expectFallback, !fallback {
            print("ВНИМАНИЕ: ожидался fallback, но он не сработал")
        }

        return Metrics(
            label: label,
            cacheStatus: cacheHit ? "hit" : (cacheMiss ? "miss" : "?"),
            metadata: metadata,
            preparation: preparation,
            firstByte: firstByte,
            download: download,
            postprocess: postprocess,
            ffprobe: ffprobe,
            total: total,
            extractions: extractions
        )
    }

    // MARK: - Fake format ID

    private static func makeFakeMetadata(_ metadata: MediaMetadata) -> MediaMetadata? {
        guard let bestHeight = metadata.videoFormats.compactMap(\.effectiveHeight).max(),
              let index = metadata.formats.firstIndex(where: { $0.effectiveHeight == bestHeight }) else {
            return nil
        }
        let original = metadata.formats[index]
        let fake = MediaFormat(
            formatID: "999999",
            ext: original.ext,
            width: original.width,
            height: original.height,
            fps: original.fps,
            videoCodec: original.videoCodec,
            audioCodec: original.audioCodec,
            totalBitrate: (original.totalBitrate ?? 0) + 100_000,
            audioBitrate: original.audioBitrate,
            fileSize: original.fileSize,
            fileSizeApprox: original.fileSizeApprox,
            formatNote: "test-only invalid id",
            language: original.language,
            hasDRM: false,
            trackPresence: original.trackPresence
        )
        var formats = metadata.formats
        formats[index] = fake
        return MediaMetadata(
            platform: metadata.platform,
            title: metadata.title,
            author: metadata.author,
            duration: metadata.duration,
            thumbnailURL: nil,
            webpageURL: metadata.webpageURL,
            extractorKey: metadata.extractorKey,
            formats: formats
        )
    }

    // MARK: - Helpers

    private static func findOutputFile(base: String, in directory: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.first {
            $0.deletingPathExtension().lastPathComponent == base
        }
    }

    private static func value(_ operation: String, _ samples: [MediaPerformanceSample]) -> Double {
        optionalValue(operation, samples) ?? 0
    }

    private static func optionalValue(
        _ operation: String,
        _ samples: [MediaPerformanceSample]
    ) -> Double? {
        samples.first(where: { $0.operation == operation })?.milliseconds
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
