import Foundation

/// Реальная проверка ограниченного режима (9A.2): публичное видео Facebook
/// с неполными метаданными форматов. Скачивание идёт через тот же
/// YTDLPDownloadEngine, очередь и FFprobe-проверку. Не входит в run-verify.
@main
struct Integration9A2 {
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
        let url = URL(string: "https://www.facebook.com/facebook/videos/10153231379946729/")!
        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-integration9a2-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        do {
            print("platform: \(MediaPlatform.detect(from: url)?.title ?? "?")")
            let metadata = try await service.metadata(for: url, platform: .facebook)
            print("metadata: title=\(metadata.title), formats=\(metadata.formats.count), limited=\(metadata.hasIncompleteVideoDetails)")
            for format in metadata.formats {
                print("  format \(format.formatID): video=\(format.videoState.rawValue), audio=\(format.audioState.rawValue), codec=\(format.videoCodec ?? "?"), size=\(format.sizeOrEstimate ?? -1)")
            }
            print("qualities: \(metadata.videoQualityOptions().map(\.title))")

            var options = MediaDownloadOptions()
            options.mode = .video
            let selection = try MediaFormatSelector.select(metadata: metadata, options: options)
            print("selection: \(selection.formatExpression), limited=\(selection.isLimitedMetadata), ext=\(selection.expectedExtension.isEmpty ? "auto" : selection.expectedExtension)")

            let destination = workRoot.appendingPathComponent("facebook.mp4")
            var jobMetadata = YTDLPDownloadEngine.metadataDictionary(options: options)
            jobMetadata["platform"] = "facebook"
            let job = DownloadJob(
                accountID: "media",
                remoteName: "",
                providerID: .media,
                engineID: .ytdlp,
                resourceType: .video,
                sourcePath: url.absoluteString,
                name: metadata.title,
                isDirectory: false,
                destinationURL: destination,
                expectedSize: selection.estimatedSize,
                allowOverwrite: true,
                metadata: jobMetadata
            )
            let engine = YTDLPDownloadEngine(
                service: service,
                cookieProvider: NoCookies(),
                workingRootProvider: { workRoot.appendingPathComponent("work", isDirectory: true) }
            )
            var lastStage: DownloadStage?
            try await engine.download(job: job) { progress in
                guard progress.stage != lastStage else { return }
                lastStage = progress.stage
                print("  stage: \(progress.stage?.title ?? "—")")
            }
            let size = MediaFileFinalizer.fileSize(atPath: job.destinationURL.path)
            print("file: \(job.destinationURL.lastPathComponent), \(size) bytes")
            try await probe(job.destinationURL, tools: tools)
            print("ИТОГ: Facebook с неполными метаданными скачан и проверен FFprobe")
        } catch {
            print("ОШИБКА ИНТЕГРАЦИИ 9A.2: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func probe(_ url: URL, tools: MediaToolPaths) async throws {
        let result = try await ProcessRunner.shared.run(
            executableURL: tools.ffprobe,
            arguments: [
                "-v", "error",
                "-show_entries", "stream=codec_type,codec_name,width,height",
                "-show_entries", "format=format_name,duration",
                "-of", "json",
                "--", url.path
            ],
            timeout: 60
        )
        guard result.exitCode == 0,
              let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let streams = object["streams"] as? [[String: Any]] else {
            throw MediaError.fileVerificationFailed("FFprobe не прочитал файл")
        }
        let types = streams.compactMap { $0["codec_type"] as? String }
        guard types.contains("video") else {
            throw MediaError.fileVerificationFailed("нет видеодорожки")
        }
        print("FFprobe: \(types.joined(separator: ","))")
        for stream in streams {
            print("  \(stream["codec_type"] ?? "?")/\(stream["codec_name"] ?? "?") \(stream["width"] ?? "")x\(stream["height"] ?? "")")
        }
    }

    private struct NoCookies: MediaCookieProviding {
        func cookies(for platform: MediaPlatform) throws -> String? { nil }
    }
}
