import Foundation

/// Реальная сетевая интеграционная проверка этапа 9A (не входит в
/// run-verify). Скачивает короткое публичное YouTube-видео и аудио,
/// проверяет результат через FFprobe и печатает фактические параметры.
@main
struct Integration9A {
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

        if CommandLine.arguments.contains("--collections") {
            await verifyCollections(service)
            return
        }

        let url = URL(string: "https://www.youtube.com/watch?v=jNQXAC9IVRw")!
        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-integration9a-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        do {
            print("platform: \(MediaPlatform.detect(from: url)?.title ?? "?")")
            let metadata = try await service.metadata(for: url, platform: .youtube)
            print("metadata: title=\(metadata.title), duration=\(metadata.duration ?? 0), formats=\(metadata.formats.count)")

            // 1. Видео: максимальное качество, авто-контейнер.
            var videoOptions = MediaDownloadOptions()
            videoOptions.mode = .video
            let videoSelection = try MediaFormatSelector.select(metadata: metadata, options: videoOptions)
            let videoJob = makeJob(
                url: url,
                name: metadata.title,
                destination: workRoot.appendingPathComponent("video.\(videoSelection.expectedExtension)"),
                options: videoOptions,
                expectedSize: videoSelection.estimatedSize
            )
            let videoEngine = YTDLPDownloadEngine(
                service: service,
                cookieProvider: NoCookies(),
                workingRootProvider: { workRoot.appendingPathComponent("work-video", isDirectory: true) }
            )
            try await download(engine: videoEngine, job: videoJob, label: "video")
            try await probe(videoJob.destinationURL, tools: tools, expectVideo: true)

            // 2. Аудио: MP3 128 Кбит/с.
            var audioOptions = MediaDownloadOptions()
            audioOptions.mode = .audio
            audioOptions.audioFormat = .mp3
            audioOptions.mp3Bitrate = 128
            let audioSelection = try MediaFormatSelector.select(metadata: metadata, options: audioOptions)
            let audioJob = makeJob(
                url: url,
                name: metadata.title,
                destination: workRoot.appendingPathComponent("audio.\(audioSelection.expectedExtension)"),
                options: audioOptions,
                expectedSize: audioSelection.estimatedSize
            )
            let audioEngine = YTDLPDownloadEngine(
                service: service,
                cookieProvider: NoCookies(),
                workingRootProvider: { workRoot.appendingPathComponent("work-audio", isDirectory: true) }
            )
            try await download(engine: audioEngine, job: audioJob, label: "audio")
            try await probe(audioJob.destinationURL, tools: tools, expectVideo: false)

            // 3. Раздельные потоки: 144p-видео + аудио, объединение FFmpeg.
            var mergeOptions = MediaDownloadOptions()
            mergeOptions.videoQualityHeight = 144
            let mergeSelection = try MediaFormatSelector.select(metadata: metadata, options: mergeOptions)
            guard mergeSelection.audioFormat != nil else {
                throw MediaError.fileVerificationFailed("для merge-теста не выбран отдельный аудиопоток")
            }
            let mergeJob = makeJob(
                url: url,
                name: metadata.title + " (merge)",
                destination: workRoot.appendingPathComponent("merge.\(mergeSelection.expectedExtension)"),
                options: mergeOptions,
                expectedSize: mergeSelection.estimatedSize
            )
            let mergeEngine = YTDLPDownloadEngine(
                service: service,
                cookieProvider: NoCookies(),
                workingRootProvider: { workRoot.appendingPathComponent("work-merge", isDirectory: true) }
            )
            try await download(engine: mergeEngine, job: mergeJob, label: "merge")
            try await probe(mergeJob.destinationURL, tools: tools, expectVideo: true)

            print("ИТОГ: реальные видео-, аудио- и merge-загрузки выполнены и проверены FFprobe")
        } catch {
            print("ОШИБКА ИНТЕГРАЦИИ: \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor
    private static func verifyCollections(_ service: YTDLPService) async {
        let urls = [
            ("playlist", "https://www.youtube.com/playlist?list=UU_x5XG1OV2P6uZZ5FSM9Ttw"),
            ("channel", "https://www.youtube.com/@GoogleDevelopers"),
            ("watch", "https://www.youtube.com/watch?v=jNQXAC9IVRw&list=UU_x5XG1OV2P6uZZ5FSM9Ttw"),
            ("pin", "https://www.pinterest.com/pin/142567144448722388/"),
            ("instagram", "https://www.instagram.com/p/C/")
        ]
        let failureCount = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for (kind, address) in urls {
                group.addTask {
                    do {
                        let url = URL(string: address)!
                        let resolver = MediaLinkResolver(service: service)
                        let result = try await resolver.resolve(url)
                        if kind == "watch" {
                            guard result.mediaMetadata?.formats.isEmpty == false else { throw MediaError.noMedia }
                            print("PASS \(kind): single video")
                        } else if kind == "playlist" || kind == "channel" {
                            guard let page = result.mediaCollection, !page.items.isEmpty else { throw MediaError.noMedia }
                            guard let start = page.nextIndex else { throw MediaError.metadataInvalid }
                            let second = try await resolver.collectionPage(for: url, start: start)
                            guard second.items.contains(where: { item in !page.items.contains(where: { $0.id == item.id }) })
                            else { throw MediaError.metadataInvalid }
                            print("PASS \(kind): \(page.items.count) entries, then \(second.items.count) at index \(start)")
                        } else {
                            guard let item = result.mediaCollection?.items.first, let index = item.photoIndex else { throw MediaError.noMedia }
                            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DownDone-photo-smoke-\(UUID())")
                            defer { try? FileManager.default.removeItem(at: directory) }
                            let job = makePhotoJob(item, directory: directory)
                            let (file, size) = try await PublicPhotoPost.download(page: item.pageURL, index: index, job: job)
                            print("PASS \(kind): \(size) bytes, .\(file.pathExtension)")
                        }
                        return true
                    } catch {
                        print("FAIL \(kind): \(error.localizedDescription)")
                        return false
                    }
                }
            }
            var failures = 0
            for await success in group where !success { failures += 1 }
            return failures
        }
        if failureCount > 0 { exit(1) }
    }

    private static func makePhotoJob(_ item: MediaCollectionItem, directory: URL) -> DownloadJob {
        DownloadJob(accountID: "media", remoteName: "", publicKey: nil, providerID: .media, engineID: .ytdlp,
                    resourceType: .file, sourcePath: item.pageURL.absoluteString, name: "photo", isDirectory: false,
                    destinationURL: directory.appendingPathComponent("photo.jpg"), expectedSize: nil, allowOverwrite: false)
    }

    @MainActor
    private static func makeJob(
        url: URL,
        name: String,
        destination: URL,
        options: MediaDownloadOptions,
        expectedSize: Int64?
    ) -> DownloadJob {
        var metadata = YTDLPDownloadEngine.metadataDictionary(options: options)
        metadata["platform"] = "youtube"
        return DownloadJob(
            accountID: "media",
            remoteName: "",
            providerID: .media,
            engineID: .ytdlp,
            resourceType: .video,
            sourcePath: url.absoluteString,
            name: name,
            isDirectory: false,
            destinationURL: destination,
            expectedSize: expectedSize,
            allowOverwrite: true,
            metadata: metadata
        )
    }

    @MainActor
    private static func download(
        engine: YTDLPDownloadEngine,
        job: DownloadJob,
        label: String
    ) async throws {
        let stages = StageBox()
        try await engine.download(job: job) { progress in
            guard progress.stage != stages.last else { return }
            stages.last = progress.stage
            print("  [\(label)] stage: \(progress.stage?.title ?? "—")")
        }
        let size = MediaFileFinalizer.fileSize(atPath: job.destinationURL.path)
        guard size > 0 else {
            throw MediaError.fileVerificationFailed("файл \(label) отсутствует")
        }
        print("  [\(label)] file: \(job.destinationURL.lastPathComponent), \(size) bytes")
    }

    private static func probe(_ url: URL, tools: MediaToolPaths, expectVideo: Bool) async throws {
        let result = try await ProcessRunner.shared.run(
            executableURL: tools.ffprobe,
            arguments: [
                "-v", "error",
                "-show_entries", "stream=codec_type,codec_name,width,height",
                "-show_entries", "format=format_name,duration,size",
                "-of", "json",
                "--", url.path
            ],
            timeout: 60
        )
        guard result.exitCode == 0 else {
            throw MediaError.fileVerificationFailed("FFprobe: \(result.stderrText)")
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let streams = object["streams"] as? [[String: Any]] else {
            throw MediaError.fileVerificationFailed("FFprobe не вернул JSON")
        }
        let types = streams.compactMap { $0["codec_type"] as? String }
        guard types.contains(expectVideo ? "video" : "audio") else {
            throw MediaError.fileVerificationFailed("ожидаемая дорожка отсутствует")
        }
        let format = object["format"] as? [String: Any]
        print("  FFprobe: streams=\(types.joined(separator: ",")), format=\(format?["format_name"] ?? "?"), duration=\(format?["duration"] ?? "?")")
        for stream in streams {
            print("    - \(stream["codec_type"] ?? "?")/\(stream["codec_name"] ?? "?") \(stream["width"] ?? "")x\(stream["height"] ?? "")")
        }
    }

    private final class StageBox: @unchecked Sendable {
        var last: DownloadStage?
    }

    private struct NoCookies: MediaCookieProviding {
        func cookies(for platform: MediaPlatform) throws -> String? { nil }
    }
}
