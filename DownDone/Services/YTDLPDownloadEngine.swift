import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Имена файлов

enum MediaFileNaming {
    static let maxBaseLength = 120

    /// Безопасное имя на основе названия видео: без разделителей пути,
    /// управляющих символов, ведущих точек и зарезервированных имён.
    static func safeBaseName(_ raw: String) -> String {
        var value = raw.precomposedStringWithCanonicalMapping
        let disallowed = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        value = String(value.unicodeScalars.map { scalar in
            disallowed.contains(scalar) ? " " : String(scalar)
        }.joined())
        value = value.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        if value.isEmpty || value == "." || value == ".." {
            value = "video"
        }
        if value.count > maxBaseLength {
            value = String(value.prefix(maxBaseLength))
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }
        let reserved: Set<String> = [
            "con", "prn", "aux", "nul",
            "com1", "com2", "com3", "com4", "com5",
            "lpt1", "lpt2", "lpt3"
        ]
        if reserved.contains(value.lowercased()) {
            value = "_" + value
        }
        return value
    }

    /// Уникальный путь в выбранной папке: не перезаписывает существующие
    /// файлы и не повторяет имена в пределах одного окна.
    static func uniqueDestination(
        baseName: String,
        extension ext: String,
        in directory: URL,
        options: MediaDownloadOptions = MediaDownloadOptions(),
        usedNames: inout Set<String>
    ) -> URL {
        let safeBase = safeBaseName(baseName)
        let safeExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let companions = options.companionFiles
        var counter = 1
        while true {
            let base = counter == 1 ? safeBase : "\(safeBase) (\(counter))"
            let name = safeExt.isEmpty ? base : "\(base).\(safeExt)"
            let names = [name] + companions.map { "\(base).\($0.destinationExtension)" }
            let occupied = names.contains {
                usedNames.contains($0.lowercased()) || FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
            if !occupied {
                usedNames.formUnion(names.map { $0.lowercased() })
                return directory.appendingPathComponent(name, isDirectory: false)
            }
            counter += 1
        }
    }
}

// MARK: - Финализация

enum MediaFileFinalizer {
    static func verifiedSourcePath(
        reported: String,
        workingDirectory: URL
    ) throws -> URL {
        let url = URL(fileURLWithPath: reported).standardizedFileURL
        let root = workingDirectory.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.path.hasPrefix(rootPrefix) else {
            throw MediaError.outputOutsideWorkingDirectory
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw MediaError.outputMissing
        }
        let resolvedRoot = root.resolvingSymlinksInPath().path + "/"
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard url.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw MediaError.outputOutsideWorkingDirectory
        }
        let size = fileSize(atPath: url.path)
        guard size > 0 else {
            throw MediaError.fileVerificationFailed(L10n.t("the file is empty."))
        }
        return url
    }

    static func destinationURL(
        job: DownloadJob,
        actualExtension: String
    ) -> URL {
        let directory = job.destinationURL.deletingLastPathComponent()
        let currentBase = job.destinationURL.deletingPathExtension().lastPathComponent
        let base = MediaFileNaming.safeBaseName(currentBase.isEmpty ? job.name : currentBase)
        let ext = actualExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let name = ext.isEmpty ? base : "\(base).\(ext.lowercased())"
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    static func mediaDestination(job: DownloadJob, actualExtension: String) -> URL {
        let candidate = destinationURL(job: job, actualExtension: actualExtension)
        guard job.metadata["mediaCollectionEntry"] == "true", candidate != job.destinationURL, !job.allowOverwrite else { return candidate }
        var taken = Set<String>()
        return MediaFileNaming.uniqueDestination(baseName: candidate.deletingPathExtension().lastPathComponent,
                                                 extension: candidate.pathExtension, in: candidate.deletingLastPathComponent(), usedNames: &taken)
    }

    static func move(from source: URL, to destination: URL, allowOverwrite: Bool) throws {
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        func publish(_ temporary: URL) -> Int32 {
            allowOverwrite ? rename(temporary.path, destination.path)
                : renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL))
        }
        func failure(_ code: Int32) -> Error {
            if code == EEXIST { return MediaError.destinationExists(destination.path) }
            return NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        if publish(source) == 0 { return }
        let code = errno
        guard code == EXDEV else { throw failure(code) }
        let staging = directory.appendingPathComponent(".downdone-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staging)
        guard fileSize(atPath: source.path) == fileSize(atPath: staging.path) else {
            throw MediaError.fileVerificationFailed(L10n.t("copy verification failed."))
        }
        guard publish(staging) == 0 else { throw failure(errno) }
        try? manager.removeItem(at: source)
    }

    static func publishMedia(
        from source: URL, to destination: URL, in workingDirectory: URL,
        options: MediaDownloadOptions, allowOverwrite: Bool
    ) throws {
        if let language = options.subtitleLanguage, !MediaLanguage.isValid(language) {
            throw MediaError.invalidURL
        }
        let base = destination.deletingPathExtension()
        let companions = options.companionFiles.map {
            (workingDirectory.appendingPathComponent($0.sourceName), base.appendingPathExtension($0.destinationExtension))
        }
        let manager = FileManager.default
        var published: [(url: URL, inode: NSNumber)] = []
        do {
            for (file, target) in companions {
                let verified = try verifiedSourcePath(reported: file.path, workingDirectory: workingDirectory)
                let directory = target.deletingLastPathComponent()
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let staging = directory.appendingPathComponent(".downdone-\(UUID().uuidString)")
                defer { try? manager.removeItem(at: staging) }
                try manager.copyItem(at: verified, to: staging)
                try verifyCompanion(at: staging, source: verified)
                let attrs = try manager.attributesOfItem(atPath: staging.path)
                guard let inode = attrs[.systemFileNumber] as? NSNumber else { throw MediaError.outputMissing }
                if renamex_np(staging.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                    published.append((target, inode))
                } else {
                    let code = errno
                    guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                    let existing = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard existing.isRegularFile == true, existing.isSymbolicLink != true,
                          manager.contentsEqual(atPath: staging.path, andPath: target.path) else {
                        throw MediaError.destinationExists(target.path)
                    }
                }
            }
            try move(from: source, to: destination, allowOverwrite: allowOverwrite)
        } catch {
            for item in published {
                let attrs = try? manager.attributesOfItem(atPath: item.url.path)
                if attrs?[.systemFileNumber] as? NSNumber == item.inode {
                    try? manager.removeItem(at: item.url)
                }
            }
            throw error
        }
    }

    static func verifyCompanion(at file: URL, source: URL) throws {
        let invalid = MediaError.fileVerificationFailed(source.lastPathComponent)
        switch source.pathExtension {
        case "jpg":
            guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let type = CGImageSourceGetType(image), UTType(type as String) == .jpeg,
                  CGImageSourceGetStatus(image) == .statusComplete, CGImageSourceGetCount(image) > 0 else { throw invalid }
        case "srt":
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let prefix = try handle.read(upToCount: 4096) ?? Data()
            let header = String(decoding: prefix, as: UTF8.self)
            let cue = #"(?m)^\d{2,}:\d{2}:\d{2},\d{3} --> \d{2,}:\d{2}:\d{2},\d{3}"#
            guard header.range(of: cue, options: .regularExpression) != nil else { throw invalid }
        default:
            throw invalid
        }
    }

    static func fileSize(atPath path: String) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let number = attributes[.size] as? NSNumber else {
            return 0
        }
        return number.int64Value
    }

    static func uniqueDirectoryKey(
        url: URL,
        options: MediaDownloadOptions
    ) -> String {
        var parts = [
            url.absoluteString,
            options.mode.rawValue,
            options.videoQualityHeight.map(String.init) ?? "best",
            options.container.rawValue,
            options.audioFormat.rawValue,
            String(options.mp3Bitrate)
        ]
        let extras = options.exportMetadata
        for key in extras.keys.sorted() {
            if let value = extras[key] { parts.append("\(key)=\(value)") }
        }
        let raw = parts.joined(separator: "|")
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Проверка итогового файла

struct ProbedMediaStream: Sendable, Equatable {
    let type: String
    let codec: String?
    let width: Int?
    let height: Int?
    let rotation: Int
    let isAttachedPicture: Bool
    var sampleRate: Int? = nil
    var channels: Int? = nil
}

struct ProbedMedia: Sendable, Equatable {
    let streams: [ProbedMediaStream]
    let formatName: String
    var duration: Double? = nil
}

struct MediaPinnedFormats: Codable, Equatable, Sendable {
    let videoFormatID: String?
    let audioFormatID: String?
}

enum MediaResumeFormatPin {
    static let fileName = "resume-formats.json"

    static func fileURL(in workingDirectory: URL) -> URL {
        workingDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    static func load(from workingDirectory: URL) -> MediaPinnedFormats? {
        let url = fileURL(in: workingDirectory)
        var statInfo = stat()
        guard lstat(url.path, &statInfo) == 0,
              (statInfo.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let data = try? Data(contentsOf: url),
              let pinned = try? JSONDecoder().decode(MediaPinnedFormats.self, from: data),
              pinned.videoFormatID != nil || pinned.audioFormatID != nil else {
            return nil
        }
        return pinned
    }

    static func save(_ selection: MediaFormatSelection, to workingDirectory: URL) {
        let url = fileURL(in: workingDirectory)
        guard selection.formatExpression != "bv*+ba/b" else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let pinned = MediaPinnedFormats(
            videoFormatID: selection.videoFormat?.formatID,
            audioFormatID: selection.audioFormat?.formatID
        )
        guard pinned.videoFormatID != nil || pinned.audioFormatID != nil,
              let data = try? JSONEncoder().encode(pinned) else {
            return
        }
        try? SecureFiles.writePrivateAtomic(data, to: url)
    }

    static func clear(in workingDirectory: URL) {
        try? FileManager.default.removeItem(at: fileURL(in: workingDirectory))
    }

    static func selectAndPersist(
        metadata: MediaMetadata,
        options: MediaDownloadOptions,
        workingDirectory: URL
    ) throws -> MediaFormatSelection {
        guard !metadata.isLive else {
            return try MediaFormatSelector.select(metadata: metadata, options: options)
        }

        if let pinned = load(from: workingDirectory),
           let pinnedSelection = tryPinnedSelection(
               pinned: pinned,
               metadata: metadata,
               options: options
           ) {
            return pinnedSelection
        }

        let selected = try MediaFormatSelector.select(metadata: metadata, options: options)
        save(selected, to: workingDirectory)
        return selected
    }

    private static func tryPinnedSelection(
        pinned: MediaPinnedFormats,
        metadata: MediaMetadata,
        options: MediaDownloadOptions
    ) -> MediaFormatSelection? {
        var pinnedFormats: [MediaFormat] = []
        switch options.mode {
        case .video:
            guard let videoID = pinned.videoFormatID,
                  let video = metadata.formats.first(where: {
                      $0.formatID == videoID && !$0.hasDRM && $0.hasVideo
                  }) else {
                return nil
            }
            pinnedFormats.append(video)
            if let audioID = pinned.audioFormatID {
                guard let audio = metadata.formats.first(where: {
                    $0.formatID == audioID && !$0.hasDRM && $0.hasAudio
                }) else {
                    return nil
                }
                if audio.formatID != video.formatID {
                    pinnedFormats.append(audio)
                }
            }
        case .audio:
            guard pinned.videoFormatID == nil,
                  let audioID = pinned.audioFormatID,
                  let audio = metadata.formats.first(where: {
                      $0.formatID == audioID && !$0.hasDRM && $0.hasAudio
                  }) else {
                return nil
            }
            pinnedFormats.append(audio)
        }

        var pinnedMetadata = metadata
        pinnedMetadata.formats = pinnedFormats
        guard let selection = try? MediaFormatSelector.select(
            metadata: pinnedMetadata,
            options: options
        ),
        selection.formatExpression != "bv*+ba/b",
        selection.videoFormat?.formatID == pinned.videoFormatID,
        selection.audioFormat?.formatID == pinned.audioFormatID else {
            return nil
        }
        return selection
    }
}

/// Сверяет фактический файл с выбором, сделанным по метаданным yt-dlp.
/// Проверяются не текстовые ярлыки, а реальные дорожки FFprobe: разрешение
/// (с учётом поворота и вертикального видео), наличие аудио, контейнер и
/// кодек. Битрейт не сравнивается: VBR не обязан совпадать с оценкой.
enum MediaFileVerifier {
    static func parse(_ data: Data) throws -> ProbedMedia {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawStreams = object["streams"] as? [[String: Any]] else {
            throw MediaError.fileVerificationFailed(L10n.t("FFprobe returned no streams."))
        }

        let streams = rawStreams.map { stream -> ProbedMediaStream in
            let tags = stream["tags"] as? [String: Any]
            let rotation = rotationValue(stream["side_data_list"]) ?? intValue(tags?["rotate"]) ?? 0
            let disposition = stream["disposition"] as? [String: Any]
            let attached = intValue(disposition?["attached_pic"]) == 1
            return ProbedMediaStream(
                type: (stream["codec_type"] as? String)?.lowercased() ?? "",
                codec: (stream["codec_name"] as? String)?.lowercased(),
                width: intValue(stream["width"]),
                height: intValue(stream["height"]),
                rotation: rotation,
                isAttachedPicture: attached,
                sampleRate: intValue(stream["sample_rate"]),
                channels: intValue(stream["channels"])
            )
        }
        let format = object["format"] as? [String: Any]
        return ProbedMedia(
            streams: streams,
            formatName: (format?["format_name"] as? String)?.lowercased() ?? "",
            duration: doubleValue(format?["duration"])
        )
    }

    static func verify(
        _ media: ProbedMedia,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        actualExtension: String,
        expectedDuration: Double? = nil
    ) throws {
        try verifyDuration(media, expectedDuration: expectedDuration)
        switch options.mode {
        case .video:
            try verifyVideo(
                media,
                options: options,
                selection: selection,
                actualExtension: actualExtension
            )
        case .audio:
            try verifyAudio(media, options: options, selection: selection, actualExtension: actualExtension)
        }
    }

    static func verifyDuration(
        _ media: ProbedMedia,
        expectedDuration: Double?
    ) throws {
        if let actual = media.duration, actual <= 0 {
            throw MediaError.fileVerificationFailed(L10n.t("the file is empty."))
        }
        guard let expected = expectedDuration, expected.isFinite, expected >= 15 else {
            return
        }
        guard let actual = media.duration, actual > 0 else {
            throw MediaError.fileVerificationFailed(L10n.t("the file is empty."))
        }
        let minAllowed = max(0, expected * 0.90 - 3.0)
        if actual < minAllowed {
            let progressDetail = L10n.f(
                "%@ of %@",
                MediaDurationFormatter.string(actual),
                MediaDurationFormatter.string(expected)
            )
            throw MediaError.fileVerificationFailed(
                "\(L10n.t("unexpected end of data")) (\(progressDetail))"
            )
        }
    }

    // MARK: Video

    private static func verifyVideo(
        _ media: ProbedMedia,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        actualExtension: String
    ) throws {
        guard let video = media.streams.first(where: { $0.type == "video" && !$0.isAttachedPicture }) else {
            throw MediaError.fileVerificationFailed(L10n.t("no video stream found in the file."))
        }
        guard let expected = selection.videoFormat else {
            throw MediaError.fileVerificationFailed(L10n.t("the selected video stream is missing from the job."))
        }

        let actualExt = normalizeExtension(actualExtension)
        if selection.isLimitedMetadata || selection.outputContainer == nil {
            // Неполные метаданные: гарантировать конкретный контейнер
            // нельзя, но файл обязан быть распознан как медиаконтейнер.
            guard !actualExt.isEmpty, isRecognizedContainer(media.formatName) else {
                let extText = actualExt.isEmpty ? L10n.t("unknown extension") : actualExt
                throw MediaError.fileVerificationFailed(
                    L10n.f("file container not recognized (%@).", extText)
                )
            }
        } else if let container = selection.outputContainer {
            guard containerMatches(container, actualExtension: actualExt, formatName: media.formatName) else {
                let extText = actualExt.isEmpty ? L10n.t("unknown") : actualExt
                throw MediaError.fileVerificationFailed(
                    L10n.f("container %@ does not match %@.", extText, container.title.uppercased())
                )
            }
        }

        if let expectedCodec = expected.videoCodec, let actualCodec = video.codec {
            guard codecMatches(expectedCodec, actualCodec) else {
                throw MediaError.fileVerificationFailed(
                    L10n.f(
                        "video codec %@ does not match selected %@.",
                        actualCodec.uppercased(),
                        expectedCodec.uppercased()
                    )
                )
            }
        }

        guard let actualWidth = video.width, let actualHeight = video.height,
              actualWidth > 0, actualHeight > 0 else {
            throw MediaError.fileVerificationFailed(L10n.t("FFprobe did not report video resolution."))
        }
        let actual = displayDimensions(width: actualWidth, height: actualHeight, rotation: video.rotation)

        if let expectedWidth = expected.width, let expectedHeight = expected.height {
            let expectedShort = max(1, min(expectedWidth, expectedHeight))
            let expectedLong = max(expectedWidth, expectedHeight)
            let actualShort = min(actual.width, actual.height)
            let actualLong = max(actual.width, actual.height)
            guard abs(actualShort - expectedShort) <= 2 else {
                throw MediaError.fileVerificationFailed(
                    L10n.f(
                        "actual resolution %lld×%lld (%lldp) does not match selected %lld×%lld (%lldp).",
                        actual.width,
                        actual.height,
                        actualShort,
                        expectedWidth,
                        expectedHeight,
                        expectedShort
                    )
                )
            }
            guard abs(actualLong - expectedLong) <= 2 else {
                throw MediaError.fileVerificationFailed(
                    L10n.f(
                        "actual resolution %lld×%lld does not match selected %lld×%lld.",
                        actual.width,
                        actual.height,
                        expectedWidth,
                        expectedHeight
                    )
                )
            }
            let expectedPortrait = expectedHeight > expectedWidth
            let actualPortrait = actual.height > actual.width
            guard expectedPortrait == actualPortrait else {
                throw MediaError.fileVerificationFailed(
                    L10n.f(
                        "frame orientation %lld×%lld does not match selected %lld×%lld.",
                        actual.width,
                        actual.height,
                        expectedWidth,
                        expectedHeight
                    )
                )
            }
        } else if let expectedHeight = expected.effectiveHeight {
            let actualShort = min(actual.width, actual.height)
            guard abs(actualShort - expectedHeight) <= 2 else {
                throw MediaError.fileVerificationFailed(
                    L10n.f(
                        "actual resolution %lld×%lld does not match selected %lldp.",
                        actual.width,
                        actual.height,
                        expectedHeight
                    )
                )
            }
        }

        let expectsAudio = selection.audioFormat != nil || expected.hasAudio
        if expectsAudio {
            guard media.streams.contains(where: { $0.type == "audio" }) else {
                throw MediaError.fileVerificationFailed(
                    L10n.t("the file has no audio stream, although one was selected.")
                )
            }
        }
    }

    // MARK: Audio

    private static func verifyAudio(
        _ media: ProbedMedia,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        actualExtension: String
    ) throws {
        guard let audio = media.streams.first(where: { $0.type == "audio" }) else {
            throw MediaError.fileVerificationFailed(L10n.t("no audio stream found in the file."))
        }

        let realVideo = media.streams.contains { stream in
            guard stream.type == "video" else { return false }
            guard !stream.isAttachedPicture else { return false }
            let codec = stream.codec ?? ""
            return !["mjpeg", "png", "bmp", "gif"].contains(codec)
        }
        guard !realVideo else {
            throw MediaError.fileVerificationFailed(L10n.t("a video stream was found in the audio file."))
        }

        let expectedExt = normalizeExtension(selection.expectedExtension)
        let actualExt = normalizeExtension(actualExtension)
        guard audioExtensionMatches(expectedExt, actual: actualExt) else {
            let extText = actualExt.isEmpty ? L10n.t("unknown") : actualExt
            throw MediaError.fileVerificationFailed(
                L10n.f("file format %@ does not match selected %@.", extText, expectedExt)
            )
        }
        guard audioContainerMatches(expectedExt, formatName: media.formatName) else {
            let formatText = media.formatName.isEmpty ? L10n.t("unknown") : media.formatName
            throw MediaError.fileVerificationFailed(
                L10n.f("container %@ does not match %@.", formatText, expectedExt.uppercased())
            )
        }

        if options.audioFormat == .wav {
            guard options.wavSampleRate == .source || audio.sampleRate == options.wavSampleRate.rawValue,
                  options.wavChannels == .source || audio.channels == options.wavChannels.rawValue else {
                throw MediaError.fileVerificationFailed(L10n.t("WAV sample rate or channel count differs from the selection."))
            }
        }

        switch options.audioFormat {
        case .mp3:
            guard let codec = audio.codec, codec == "mp3" else {
                let codecText = audio.codec?.uppercased() ?? L10n.t("unknown")
                throw MediaError.fileVerificationFailed(
                    L10n.f("codec %@ does not match MP3.", codecText)
                )
            }
        case .m4a:
            guard let codec = audio.codec, ["aac", "alac"].contains(codec) else {
                let codecText = audio.codec?.uppercased() ?? L10n.t("unknown")
                throw MediaError.fileVerificationFailed(
                    L10n.f("codec %@ does not match M4A/AAC.", codecText)
                )
            }
        case .flac, .wav:
            let matches = options.audioFormat == .flac
                ? audio.codec == "flac"
                : audio.codec?.hasPrefix("pcm_") == true
            guard matches else {
                throw MediaError.fileVerificationFailed(
                    L10n.f("audio codec %@ does not match selected %@.",
                           audio.codec?.uppercased() ?? L10n.t("unknown"), options.audioFormat.title)
                )
            }
        case .original:
            if let expectedCodec = selection.audioFormat?.audioCodec, let actualCodec = audio.codec {
                guard codecMatches(expectedCodec, actualCodec) else {
                    throw MediaError.fileVerificationFailed(
                        L10n.f(
                            "audio codec %@ does not match selected %@.",
                            actualCodec.uppercased(),
                            expectedCodec.uppercased()
                        )
                    )
                }
            }
        }
    }

    // MARK: Helpers

    static func displayDimensions(
        width: Int,
        height: Int,
        rotation: Int
    ) -> (width: Int, height: Int) {
        let normalized = ((rotation % 360) + 360) % 360
        if normalized == 90 || normalized == 270 {
            return (width: height, height: width)
        }
        return (width: width, height: height)
    }

    static func isRecognizedContainer(_ formatName: String) -> Bool {
        let name = formatName.lowercased()
        return ["mp4", "mov", "matroska", "webm", "avi", "flv", "mpeg", "ogg", "3gp"]
            .contains { name.contains($0) }
    }

    static func containerMatches(
        _ container: MediaContainer,
        actualExtension: String,
        formatName: String
    ) -> Bool {
        let ext = normalizeExtension(actualExtension)
        let name = formatName.lowercased()
        switch container {
        case .mp4:
            return (ext == "mp4" || ext == "mov" || ext == "m4v")
                && (name.contains("mp4") || name.contains("mov"))
        case .mkv:
            return ext == "mkv" && name.contains("matroska")
        case .webm:
            return ext == "webm" && name.contains("webm")
        case .auto:
            return true
        }
    }

    static func audioExtensionMatches(_ expected: String, actual: String) -> Bool {
        if expected == actual { return true }
        if expected == "m4a", actual == "mp4" || actual == "m4a" { return true }
        if expected == "mp4", actual == "m4a" || actual == "mp4" { return true }
        return false
    }

    static func audioContainerMatches(_ expected: String, formatName: String) -> Bool {
        let name = formatName.lowercased()
        switch expected {
        case "mp3":
            return name.contains("mp3")
        case "m4a", "mp4":
            return name.contains("mp4") || name.contains("m4a") || name.contains("mov")
        case "webm":
            return name.contains("webm")
        case "ogg", "opus", "oga":
            return name.contains("ogg")
        case "aac":
            return name.contains("aac") || name.contains("adts")
        case "flac":
            return name.contains("flac")
        case "wav":
            return name.contains("wav")
        default:
            // Неизвестный оригинальный контейнер: расширение уже проверено,
            // навязывать конкретное имя формата не будем.
            return true
        }
    }

    static func codecMatches(_ expected: String, _ actual: String) -> Bool {
        let expected = expected.lowercased()
        let actual = actual.lowercased()
        if expected == actual { return true }
        switch expected {
        case "h264":
            return ["h264", "avc1"].contains(actual)
        case "hevc":
            return ["hevc", "h265"].contains(actual)
        case "av1":
            return ["av1", "av01"].contains(actual)
        case "vp9":
            return ["vp9", "vp09"].contains(actual)
        case "vp8":
            return ["vp8", "vp08"].contains(actual)
        case "aac":
            return ["aac", "mp4a"].contains(actual)
        case "mp3":
            return ["mp3", "mp3float"].contains(actual)
        default:
            return false
        }
    }

    static func normalizeExtension(_ value: String) -> String {
        value
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
    }

    private static func rotationValue(_ value: Any?) -> Int? {
        guard let list = value as? [[String: Any]] else { return nil }
        for item in list {
            if let rotation = intValue(item["rotation"]) { return rotation }
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        switch value {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value)
        case let value as Double: return value.isFinite ? Int(value) : nil
        default: return nil
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        switch value {
        case let value as Double: return value.isFinite ? value : nil
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue.isFinite ? value.doubleValue : nil
        case let value as String:
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Double(trimmed), parsed.isFinite else { return nil }
            return parsed
        default: return nil
        }
    }
}

/// Повторный анализ допускается только для устаревшего format ID и только
/// если использовался кеш. Сеть, отмена, место и FFmpeg не повторяются.
enum MediaDownloadRetryPolicy {
    static func shouldAnalyzeAgain(after error: Error, usedCache: Bool) -> Bool {
        guard usedCache, let mediaError = error as? MediaError else { return false }
        return mediaError.isFormatUnavailable
    }
}

// MARK: - Движок

/// Скачивание через встроенный yt-dlp с общей очередью DownloadManager.
/// Исходная страница хранится в sourcePath; временные медиассылки не
/// сохраняются и получаются заново при каждом запуске/повторе.
@MainActor
final class YTDLPDownloadEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .ytdlp

    private let service: YTDLPService
    private let cookieProvider: any MediaCookieProviding
    private let runner: ProcessRunner
    private let workingRootProvider: @Sendable () -> URL
    private let performanceTrace: MediaPerformanceTrace?
    private let cache: MediaMetadataCache
    private var pauseRequested: Set<UUID> = []
    private var runningTasks: [UUID: Task<Void, Error>] = [:]
    private var activeDirectories = Set<URL>()
    private let nonPausableJobs = MediaJobIDSetBox()

    nonisolated private static let nonPausableStages: Set<DownloadStage> = [
        .merging,
        .converting,
        .verifying,
        .finishing
    ]

    init(
        service: YTDLPService? = nil,
        cookieProvider: (any MediaCookieProviding)? = nil,
        runner: ProcessRunner = .shared,
        workingRootProvider: @escaping @Sendable () -> URL = {
            ApplicationPaths.dataDirectory().appendingPathComponent("media", isDirectory: true)
        },
        performanceTrace: MediaPerformanceTrace? = nil,
        cache: MediaMetadataCache = .shared
    ) {
        let cookieProvider = cookieProvider ?? MediaCookieStore()
        self.cookieProvider = cookieProvider
        self.service = service ?? YTDLPService(cookieProvider: cookieProvider)
        self.runner = runner
        self.workingRootProvider = workingRootProvider
        self.performanceTrace = performanceTrace
        self.cache = cache
    }

    func pause(jobID: UUID) async {
        guard !nonPausableJobs.contains(jobID) else { return }
        pauseRequested.insert(jobID)
        runningTasks[jobID]?.cancel()
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            runningTasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
            nonPausableJobs.remove(job.id)
        }

        if Task.isCancelled {
            throw CancellationError()
        }
        if pauseRequested.remove(job.id) != nil {
            throw DownloadEngineError.pausedByUser
        }

        let task = Task { @MainActor in
            try await self.performDownload(job: job, progress: progress)
        }
        runningTasks[job.id] = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            if pauseRequested.remove(job.id) != nil && !Task.isCancelled {
                throw DownloadEngineError.pausedByUser
            }
            throw CancellationError()
        }
    }

    private func performDownload(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let sourceURL = URL(string: job.sourcePath),
              let platform = MediaPlatform.detect(from: sourceURL) else {
            throw MediaError.unsupportedPlatform
        }
        if let raw = job.metadata["mediaPhotoIndex"] {
            guard let index = Int(raw), index >= 0 else { throw MediaError.metadataInvalid }
            progress(DownloadEngineProgress(bytes: 0, totalBytes: nil, stage: .downloading, indeterminate: true))
            let (destination, size) = try await PublicPhotoPost.download(page: sourceURL, index: index, job: job)
            progress(DownloadEngineProgress(bytes: size, totalBytes: size, stage: .finishing,
                                            deliveredName: destination.lastPathComponent, deliveredDestinationURL: destination))
            return
        }
        let options = Self.options(from: job.metadata)
        let trace = performanceTrace ?? MediaPerformanceTrace(name: "media-engine")
        let totalStart = trace.checkpoint()
        defer {
            trace.record("engine.total", since: totalStart)
            trace.logSummary()
        }

        let toolsStart = trace.checkpoint()
        let tools = try service.tools()
        trace.record("engine.tools", since: toolsStart)

        progress(DownloadEngineProgress(
            bytes: 0,
            totalBytes: job.expectedSize,
            stage: .preparing
        ))

        // 1. Свежие метаданные, если есть валидный снимок (9A.2).
        // TTL и контекст авторизации проверяются здесь — после ожидания
        // в очереди, а не при постановке задания.
        let authContext = service.metadataCacheContext(for: platform)
        let requestedLive = job.metadata["mediaLiveMinutes"] != nil
        var metadata: MediaMetadata
        var selection: MediaFormatSelection
        var usedCache = false

        if !requestedLive, let cached = cache.lookup(
            url: sourceURL,
            platform: platform,
            authContext: authContext
        ) {
            do {
                let selectionStart = trace.checkpoint()
                selection = try MediaFormatSelector.select(metadata: cached, options: options)
                trace.record("engine.selection", since: selectionStart)
                metadata = cached
                usedCache = true
                trace.record("engine.cacheHit")
            } catch {
                // Снимок устарел по форматам/качеству: один полный анализ.
                cache.invalidate(
                    url: sourceURL,
                    platform: platform,
                    authContext: authContext
                )
                trace.record("engine.cacheStale")
                let metadataStart = trace.checkpoint()
                metadata = try await service.metadata(
                    for: sourceURL,
                    platform: platform,
                    trace: trace
                )
                trace.record("engine.metadata", since: metadataStart)
                cache.store(metadata, url: sourceURL, platform: platform, authContext: authContext)
                let selectionStart = trace.checkpoint()
                selection = try MediaFormatSelector.select(metadata: metadata, options: options)
                trace.record("engine.selection", since: selectionStart)
            }
        } else {
            trace.record("engine.cacheMiss")
            let metadataStart = trace.checkpoint()
            metadata = try await service.metadata(
                for: sourceURL,
                platform: platform,
                trace: trace
            )
            trace.record("engine.metadata", since: metadataStart)
            if requestedLive && !metadata.isLive {
                throw MediaError.unavailable(L10n.t("This live broadcast has ended."))
            }
            cache.store(metadata, url: sourceURL, platform: platform, authContext: authContext)
            let selectionStart = trace.checkpoint()
            selection = try MediaFormatSelector.select(metadata: metadata, options: options)
            trace.record("engine.selection", since: selectionStart)
        }
        try Task.checkCancellation()

        let workingRoot = workingRootProvider().standardizedFileURL
        let key = MediaFileFinalizer.uniqueDirectoryKey(url: sourceURL, options: options)
        let recordingLive = metadata.isLive
        let transferID = job.metadata["mediaTransferID"].flatMap(UUID.init(uuidString:))
        let resumeDirectory = workingRoot.appendingPathComponent(transferID?.uuidString ?? key, isDirectory: true)
        // Simultaneous retries of the same history entry must never mutate the same files.
        let temporary = recordingLive || activeDirectories.contains(resumeDirectory)
        let workingDirectory = temporary
            ? workingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            : resumeDirectory
        activeDirectories.insert(workingDirectory)
        defer {
            activeDirectories.remove(workingDirectory)
            if temporary { try? FileManager.default.removeItem(at: workingDirectory) }
        }
        let directoryStart = trace.checkpoint()
        try SecureFiles.ensurePrivateDirectory(workingDirectory)
        trace.record("engine.workdir", since: directoryStart)

        if !recordingLive {
            let pinStart = trace.checkpoint()
            selection = try MediaResumeFormatPin.selectAndPersist(
                metadata: metadata,
                options: options,
                workingDirectory: workingDirectory
            )
            trace.record("engine.pinSelection", since: pinStart)

            if !temporary,
               let recovered = try await sanitizeWorkingDirectory(
                   workingDirectory,
                   tools: tools,
                   options: options,
                   selection: selection,
                   expectedDuration: metadata.duration
               ) {
                try Task.checkCancellation()
                try finalizeDownloadedMedia(
                    source: recovered.source,
                    actualExtension: recovered.actualExtension,
                    workingDirectory: workingDirectory,
                    job: job,
                    options: options,
                    selection: selection,
                    trace: trace,
                    progress: progress
                )
                return
            }
        }

        // 3. Скачивание + постобработка силами yt-dlp/FFmpeg.
        let jobID = job.id
        let nonPausableJobs = self.nonPausableJobs
        let forwardProgress: @Sendable (MediaProgressEvent) -> Void = { event in
            if Self.nonPausableStages.contains(event.stage) {
                nonPausableJobs.insert(jobID)
            }
            Task { @MainActor in
                progress(DownloadEngineProgress(
                    bytes: event.bytes,
                    totalBytes: event.totalBytes,
                    speed: event.speed,
                    eta: event.eta,
                    stage: event.stage,
                    indeterminate: event.indeterminate
                ))
            }
        }
        let downloadStart = trace.checkpoint()
        let result: MediaDownloadResult
        do {
            result = try await service.download(
                url: sourceURL,
                platform: platform,
                metadata: metadata,
                selection: selection,
                options: options,
                workingDirectory: workingDirectory,
                trace: trace,
                progress: forwardProgress
            )
        } catch let error where MediaDownloadRetryPolicy.shouldAnalyzeAgain(after: error, usedCache: usedCache) {
            // Формат из снимка исчез: ровно один полный анализ и повтор.
            // Другие ошибки (сеть, отмена, FFmpeg, место) не повторяем.
            trace.record("engine.fallbackMetadata")
            cache.invalidate(
                url: sourceURL,
                platform: platform,
                authContext: authContext
            )
            if !recordingLive {
                MediaResumeFormatPin.clear(in: workingDirectory)
            }
            progress(DownloadEngineProgress(
                bytes: 0,
                totalBytes: job.expectedSize,
                stage: .preparing
            ))
            let metadataStart = trace.checkpoint()
            metadata = try await service.metadata(
                for: sourceURL,
                platform: platform,
                trace: trace
            )
            trace.record("engine.metadata", since: metadataStart)
            cache.store(metadata, url: sourceURL, platform: platform, authContext: authContext)
            let selectionStart = trace.checkpoint()
            if metadata.isLive {
                selection = try MediaFormatSelector.select(metadata: metadata, options: options)
            } else {
                selection = try MediaResumeFormatPin.selectAndPersist(
                    metadata: metadata,
                    options: options,
                    workingDirectory: workingDirectory
                )
            }
            trace.record("engine.selection", since: selectionStart)
            if !metadata.isLive, !temporary {
                _ = try await sanitizeWorkingDirectory(
                    workingDirectory,
                    tools: tools,
                    options: options,
                    selection: selection,
                    expectedDuration: metadata.duration
                )
            }
            result = try await service.download(
                url: sourceURL,
                platform: platform,
                metadata: metadata,
                selection: selection,
                options: options,
                workingDirectory: workingDirectory,
                trace: trace,
                progress: forwardProgress
            )
        }
        trace.record("engine.download", since: downloadStart)
        try Task.checkCancellation()

        let source = try MediaFileFinalizer.verifiedSourcePath(
            reported: result.toolOutput.filePath,
            workingDirectory: workingDirectory
        )

        // 4. Проверка контейнера, дорожек, разрешения и кодека через FFprobe.
        nonPausableJobs.insert(job.id)
        progress(DownloadEngineProgress(
            bytes: 0,
            totalBytes: nil,
            stage: .verifying,
            indeterminate: true
        ))
        let actualExt = (result.toolOutput.ext ?? source.pathExtension).lowercased()
        let verifyStart = trace.checkpoint()
        try await verifyMedia(
            at: source,
            tools: tools,
            options: options,
            selection: selection,
            actualExtension: actualExt,
            expectedDuration: metadata.isLive ? nil : metadata.duration
        )
        trace.record("engine.ffprobe", since: verifyStart)
        try Task.checkCancellation()

        try finalizeDownloadedMedia(
            source: source,
            actualExtension: actualExt,
            workingDirectory: workingDirectory,
            job: job,
            options: options,
            selection: selection,
            trace: trace,
            progress: progress
        )
    }

    func cancelQueued(job: DownloadJob) async {
        // Keep partial downloads so the user can resume the saved transfer.
    }

    func cleanupRemovedJob(_ job: DownloadJob) {
        guard job.engineID == .ytdlp else { return }
        let workingRoot = workingRootProvider().standardizedFileURL
        let directoryName: String
        if let transferID = job.metadata["mediaTransferID"].flatMap(UUID.init(uuidString:)) {
            directoryName = transferID.uuidString
        } else if let sourceURL = URL(string: job.sourcePath) {
            let options = Self.options(from: job.metadata)
            directoryName = MediaFileFinalizer.uniqueDirectoryKey(url: sourceURL, options: options)
        } else {
            return
        }
        guard !directoryName.isEmpty,
              directoryName != ".",
              directoryName != "..",
              !directoryName.contains("/") else {
            return
        }

        var rootStat = stat()
        guard lstat(workingRoot.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return
        }

        let candidate = workingRoot.appendingPathComponent(directoryName, isDirectory: true).standardizedFileURL
        guard candidate.deletingLastPathComponent() == workingRoot,
              candidate != workingRoot else {
            return
        }
        let resolvedCandidate = candidate.resolvingSymlinksInPath()
        guard !activeDirectories.contains(where: {
            $0.standardizedFileURL == candidate || $0.standardizedFileURL.resolvingSymlinksInPath() == resolvedCandidate
        }),
        !MediaWorkingDirectoryRegistry.isActive(candidate) else {
            return
        }

        var statInfo = stat()
        guard lstat(candidate.path, &statInfo) == 0,
              (statInfo.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink != true,
              values?.isDirectory == true,
              resolvedCandidate.deletingLastPathComponent() == workingRoot.resolvingSymlinksInPath() else {
            return
        }

        try? FileManager.default.removeItem(at: candidate)
    }

    struct RecoveredMediaFile: Sendable, Equatable {
        let source: URL
        let actualExtension: String
    }

    /// Cleans up leftover temporary/truncated files from interrupted post-processing
    /// before relaunching yt-dlp, or recovers an already-verified output ready for publishing.
    func sanitizeWorkingDirectory(
        _ workingDirectory: URL,
        tools: MediaToolPaths,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        expectedDuration: Double?
    ) async throws -> RecoveredMediaFile? {
        let manager = FileManager.default
        guard let rawEntries = try? manager.contentsOfDirectory(
            at: workingDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var entries: [URL] = []
        for entry in rawEntries {
            let name = entry.lastPathComponent
            if Self.isTempMergeFile(name) {
                try? manager.removeItem(at: entry)
                continue
            }
            let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true, name.hasPrefix("source.") {
                try? manager.removeItem(at: entry)
                continue
            }
            if values?.isRegularFile == true, values?.isSymbolicLink != true {
                entries.append(entry)
            }
        }

        let hasPartialOrStreamFiles = entries.contains { entry in
            let name = entry.lastPathComponent
            return Self.isPartialFile(name) || Self.isFormatStreamFile(name)
        }
        let finalCandidates = entries.filter { Self.isFinalizedSourceCandidate($0.lastPathComponent) }

        if hasPartialOrStreamFiles {
            for candidate in finalCandidates {
                try? manager.removeItem(at: candidate)
            }
            return nil
        }

        guard !finalCandidates.isEmpty else {
            return nil
        }

        let targetExt = MediaFileVerifier.normalizeExtension(selection.expectedExtension)
        let rawSourceExt: String? = {
            if options.mode == .audio && selection.requiresAudioConversion {
                return selection.audioFormat.map { MediaFileVerifier.normalizeExtension($0.ext) }
            }
            if options.mode == .video && selection.requiresRemux {
                return selection.videoFormat.map { MediaFileVerifier.normalizeExtension($0.ext) }
            }
            return nil
        }()

        if finalCandidates.count > 1 {
            if let rawExt = rawSourceExt, !rawExt.isEmpty, rawExt != targetExt {
                let rawMatches = finalCandidates.filter {
                    MediaFileVerifier.normalizeExtension($0.pathExtension) == rawExt
                }
                if rawMatches.count == 1, let preserved = rawMatches.first {
                    for candidate in finalCandidates where candidate != preserved {
                        try? manager.removeItem(at: candidate)
                    }
                    do {
                        try await verifyRawSourceStream(
                            at: preserved,
                            tools: tools,
                            options: options,
                            expectedDuration: expectedDuration
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try? manager.removeItem(at: preserved)
                    }
                    return nil
                }
            }
            for candidate in finalCandidates {
                try? manager.removeItem(at: candidate)
            }
            return nil
        }

        let candidate = finalCandidates[0]
        let candidateExt = MediaFileVerifier.normalizeExtension(candidate.pathExtension)

        if let rawExt = rawSourceExt, !rawExt.isEmpty, candidateExt == rawExt, candidateExt != targetExt {
            do {
                try await verifyRawSourceStream(
                    at: candidate,
                    tools: tools,
                    options: options,
                    expectedDuration: expectedDuration
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? manager.removeItem(at: candidate)
            }
            return nil
        }

        guard MediaFileFinalizer.fileSize(atPath: candidate.path) > 0 else {
            try? manager.removeItem(at: candidate)
            return nil
        }

        do {
            try await verifyMedia(
                at: candidate,
                tools: tools,
                options: options,
                selection: selection,
                actualExtension: candidateExt,
                expectedDuration: expectedDuration
            )
            for (sourceName, _) in options.companionFiles {
                let companionURL = workingDirectory.appendingPathComponent(sourceName)
                do {
                    let verifiedCompanion = try MediaFileFinalizer.verifiedSourcePath(
                        reported: companionURL.path,
                        workingDirectory: workingDirectory
                    )
                    try MediaFileFinalizer.verifyCompanion(at: verifiedCompanion, source: verifiedCompanion)
                } catch {
                    try? manager.removeItem(at: companionURL)
                    throw error
                }
            }
            return RecoveredMediaFile(source: candidate, actualExtension: candidateExt)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try? manager.removeItem(at: candidate)
            return nil
        }
    }

    private func finalizeDownloadedMedia(
        source: URL,
        actualExtension: String,
        workingDirectory: URL,
        job: DownloadJob,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        trace: MediaPerformanceTrace,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) throws {
        // 5. Перенос в выбранную папку с защитой от перезаписи.
        nonPausableJobs.insert(job.id)
        progress(DownloadEngineProgress(
            bytes: 0,
            totalBytes: nil,
            stage: .finishing,
            indeterminate: true
        ))
        let destination = MediaFileFinalizer.mediaDestination(
            job: job,
            actualExtension: actualExtension.isEmpty ? selection.expectedExtension : actualExtension
        )
        let moveStart = trace.checkpoint()
        try MediaFileFinalizer.publishMedia(
            from: source, to: destination, in: workingDirectory, options: options,
            allowOverwrite: job.allowOverwrite
        )
        trace.record("engine.move", since: moveStart)

        let finalSize = MediaFileFinalizer.fileSize(atPath: destination.path)
        guard finalSize > 0 else {
            throw MediaError.fileVerificationFailed(L10n.t("final file is empty after moving."))
        }

        if destination != job.destinationURL {
            progress(DownloadEngineProgress(bytes: finalSize, totalBytes: finalSize, stage: .finishing,
                                            deliveredName: destination.lastPathComponent, deliveredDestinationURL: destination))
        }
        // Успех: рабочая папка с part-файлами больше не нужна.
        try? FileManager.default.removeItem(at: workingDirectory)
    }

    private static func isTempMergeFile(_ name: String) -> Bool {
        name.hasPrefix("source.temp.") || name == "source.temp"
    }

    private static func isPartialFile(_ name: String) -> Bool {
        name.hasSuffix(".part") || name.hasSuffix(".ytdl") || name.contains(".part-Frag")
    }

    private static func isFormatStreamFile(_ name: String) -> Bool {
        guard name.hasPrefix("source.") else { return false }
        let rest = name.dropFirst("source.".count)
        // Matches yt-dlp intermediate stream files like source.f137.mp4, not finalized source.flac.
        return rest.hasPrefix("f") && rest.dropFirst().contains(".")
    }

    private static func isIgnoredHelperFile(_ name: String) -> Bool {
        (name.hasPrefix("cookies-") && name.hasSuffix(".txt")) || name == MediaResumeFormatPin.fileName
    }

    private static func isFinalizedSourceCandidate(_ name: String) -> Bool {
        name.hasPrefix("source.")
            && !isTempMergeFile(name)
            && !isPartialFile(name)
            && !isFormatStreamFile(name)
            && !isIgnoredHelperFile(name)
    }

    // MARK: - Metadata options

    static func options(from metadata: [String: String]) -> MediaDownloadOptions {
        var options = MediaDownloadOptions()
        if let mode = metadata["mediaMode"].flatMap(MediaMode.init(rawValue:)) {
            options.mode = mode
        }
        if let raw = metadata["mediaQuality"], raw != "best" {
            options.videoQualityHeight = Int(raw)
        }
        if let container = metadata["mediaContainer"].flatMap(MediaContainer.init(rawValue:)) {
            options.container = container
        }
        if let audio = metadata["mediaAudioFormat"].flatMap(MediaAudioFormat.init(rawValue:)) {
            options.audioFormat = audio
        }
        if let bitrate = metadata["mediaMp3Bitrate"].flatMap(Int.init),
           MediaDownloadOptions.mp3Bitrates.contains(bitrate) {
            options.mp3Bitrate = bitrate
        }
        if let minutes = metadata["mediaLiveMinutes"].flatMap(Int.init), MediaDownloadOptions.liveDurations.contains(minutes) {
            options.liveRecordingMinutes = minutes
        }
        options.audioLanguage = metadata["mediaAudioLanguage"]
        options.subtitleLanguage = metadata["mediaSubtitleLanguage"]
        options.saveCover = metadata["mediaSaveCover"] == "true"
        options.wavSampleRate = metadata["mediaWavSampleRate"].flatMap(Int.init).flatMap(MediaSampleRate.init(rawValue:)) ?? .source
        options.wavChannels = metadata["mediaWavChannels"].flatMap(Int.init).flatMap(MediaChannelCount.init(rawValue:)) ?? .source
        return options
    }

    static func metadataDictionary(options: MediaDownloadOptions) -> [String: String] {
        var result: [String: String] = [
            "media": "true",
            "mediaMode": options.mode.rawValue,
            "mediaContainer": options.container.rawValue,
            "mediaAudioFormat": options.audioFormat.rawValue,
            "mediaQuality": options.videoQualityHeight.map(String.init) ?? "best"
        ]
        if options.mode == .audio && options.audioFormat == .mp3 {
            result["mediaMp3Bitrate"] = String(options.mp3Bitrate)
        }
        result.merge(options.exportMetadata) { _, new in new }
        return result
    }

    // MARK: - FFprobe

    private func probeMedia(at url: URL, tools: MediaToolPaths) async throws -> ProbedMedia {
        let result: ProcessResult
        do {
            result = try await runner.run(
                executableURL: tools.ffprobe,
                arguments: [
                    "-v", "error",
                    "-protocol_whitelist", "file",
                    "-show_entries",
                    "stream=codec_type,codec_name,width,height,sample_rate,channels"
                        + ":stream_side_data=rotation"
                        + ":stream_tags=rotate:stream_disposition=attached_pic"
                        + ":format=format_name,duration",
                    "-of", "json",
                    "--",
                    url.path
                ],
                timeout: 60,
                environment: ["PATH": "\(tools.helpersDirectory.path):/usr/bin:/bin"],
                outputLimit: 4 * 1024 * 1024
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MediaError.fileVerificationFailed(
                L10n.f("FFprobe failed to start: %@", error.localizedDescription)
            )
        }

        guard result.exitCode == 0, !result.timedOut else {
            throw MediaError.fileVerificationFailed(L10n.t("FFprobe could not read the file."))
        }
        do {
            return try MediaFileVerifier.parse(result.stdout)
        } catch {
            // Оставляем файл на месте: пользователь/разработчик может
            // проверить его вручную, а задание не считается успешным.
            throw MediaError.fileVerificationFailed(
                (error as? LocalizedError)?.errorDescription
                    ?? L10n.f("FFprobe returned no streams. File kept at: %@", url.path)
            )
        }
    }

    private func verifyRawSourceStream(
        at url: URL,
        tools: MediaToolPaths,
        options: MediaDownloadOptions,
        expectedDuration: Double?
    ) async throws {
        guard MediaFileFinalizer.fileSize(atPath: url.path) > 0 else {
            throw MediaError.fileVerificationFailed(L10n.t("the file is empty."))
        }
        let media = try await probeMedia(at: url, tools: tools)
        try MediaFileVerifier.verifyDuration(media, expectedDuration: expectedDuration)
        switch options.mode {
        case .audio:
            guard media.streams.contains(where: { $0.type == "audio" }) else {
                throw MediaError.fileVerificationFailed(L10n.t("no audio stream found in the file."))
            }
        case .video:
            guard media.streams.contains(where: { $0.type == "video" && !$0.isAttachedPicture }) else {
                throw MediaError.fileVerificationFailed(L10n.t("no video stream found in the file."))
            }
        }
    }

    private func verifyMedia(
        at url: URL,
        tools: MediaToolPaths,
        options: MediaDownloadOptions,
        selection: MediaFormatSelection,
        actualExtension: String,
        expectedDuration: Double? = nil
    ) async throws {
        let media = try await probeMedia(at: url, tools: tools)
        do {
            try MediaFileVerifier.verify(
                media,
                options: options,
                selection: selection,
                actualExtension: actualExtension,
                expectedDuration: expectedDuration
            )
        } catch let error as MediaError {
            if case .fileVerificationFailed(let details) = error {
                throw MediaError.fileVerificationFailed(
                    L10n.f("%@ File kept for diagnostics: %@", details, url.path)
                )
            }
            throw error
        }
    }
}

private final class MediaJobIDSetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<UUID> = []

    func insert(_ id: UUID) {
        lock.withLock { _ = ids.insert(id) }
    }

    func remove(_ id: UUID) {
        lock.withLock { _ = ids.remove(id) }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { ids.contains(id) }
    }
}
