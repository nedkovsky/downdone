import Foundation

/// Разбор структурированного JSON yt-dlp. В модель попадают только
/// безопасные поля; временные CDN-адреса, заголовки, cookies и полный
/// исходный JSON не сохраняются.
enum MediaMetadataParser {
    static let maxFormats = 250

    static func parse(
        data: Data,
        requestedURL: URL,
        platform: MediaPlatform
    ) throws -> MediaMetadata {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw MediaError.metadataInvalid
        }

        return try parse(root: root, requestedURL: requestedURL, platform: platform)
    }

    static func parse(root: [String: Any], requestedURL: URL, platform: MediaPlatform) throws -> MediaMetadata {
        if let type = root["_type"] as? String, type == "playlist" {
            throw MediaError.collectionNeedsSelection
        }
        if let entries = root["entries"] as? [Any], entries.count > 1 {
            throw MediaError.collectionNeedsSelection
        }
        let liveStatus = root["live_status"] as? String
        if liveStatus == "is_upcoming" {
            throw MediaError.liveUpcoming
        }
        let isLive = liveStatus == "is_live" || (root["is_live"] as? Bool) == true

        let extractorKey = root["extractor_key"] as? String
            ?? root["extractor"] as? String
        let resolvedPlatform = MediaPlatform.platform(forExtractor: extractorKey)
            ?? platform

        let rawFormats = (root["formats"] as? [Any]) ?? []
        var formats: [MediaFormat] = []
        formats.reserveCapacity(min(rawFormats.count, maxFormats))

        for raw in rawFormats.prefix(maxFormats) {
            guard let dict = raw as? [String: Any] else { continue }
            if let parsed = parseFormat(dict) {
                formats.append(parsed)
            }
        }

        // The resolver handles photo posts separately when there are no audio or video tracks.
        guard formats.contains(where: { $0.hasVideo || $0.hasAudio }) else {
            throw MediaError.noMedia
        }

        let title = (root["title"] as? String)
            .map(cleanText)
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? L10n.t("Untitled")

        let author = firstString(root, keys: ["uploader", "channel", "creator", "artist"])
            .map(cleanText)
            .flatMap { $0.isEmpty ? nil : $0 }

        let duration = number(root["duration"]).flatMap { $0 > 0 ? $0 : nil }

        let thumbnail = (root["thumbnail"] as? String).flatMap { raw -> URL? in
            guard let url = URL(string: raw), url.scheme?.lowercased() == "https" else {
                return nil
            }
            return url
        }

        let webpage = (root["webpage_url"] as? String).flatMap(URL.init(string:))
            ?? requestedURL

        var subtitleLanguages: Set<String> = []
        for field in ["subtitles", "automatic_captions"] {
            for (language, value) in root[field] as? [String: Any] ?? [:] {
                guard MediaLanguage.isValid(language), let tracks = value as? [[String: Any]],
                      tracks.contains(where: { ["vtt", "srt", "ass", "ttml"].contains($0["ext"] as? String ?? "") }) else { continue }
                subtitleLanguages.insert(language)
            }
        }

        return MediaMetadata(
            platform: resolvedPlatform,
            title: title,
            author: author,
            duration: duration,
            thumbnailURL: thumbnail,
            webpageURL: webpage,
            extractorKey: extractorKey,
            formats: formats,
            isLive: isLive,
            subtitleLanguages: subtitleLanguages.sorted()
        )
    }

    private static func parseFormat(_ dict: [String: Any]) -> MediaFormat? {
        guard let rawID = dict["format_id"].map(String.init(describing:)),
              !rawID.isEmpty else {
            return nil
        }
        let ext = (dict["ext"] as? String)?.lowercased() ?? ""
        let rawVideoCodec = dict["vcodec"] as? String
        let rawAudioCodec = dict["acodec"] as? String
        let videoCodec = normalizedVideoCodec(rawVideoCodec)
        let audioCodec = normalizedAudioCodec(rawAudioCodec)
        let width = intValue(dict["width"])
        let height = intValue(dict["height"])

        // Отсутствующее поле — не подтверждённое отсутствие дорожки.
        // Facebook sd/hd: video_ext=mp4, audio_ext=none, без кодеков и
        // разрешения. Такие форматы остаются кандидатами ограниченного
        // режима, но не получают выдуманных codec/height.
        let videoState = trackState(
            rawCodec: rawVideoCodec,
            rawExt: dict["video_ext"] as? String,
            hasDimensions: (width ?? 0) > 0 || (height ?? 0) > 0,
            isVideo: true,
            otherState: .unknown
        )
        let audioState = trackState(
            rawCodec: rawAudioCodec,
            rawExt: dict["audio_ext"] as? String,
            hasDimensions: false,
            isVideo: false,
            otherState: videoState
        )
        // Формат, тип которого достоверно определить нельзя, не считается
        // ни видео, ни аудио и не предлагается к скачиванию.
        guard videoState == .present || audioState == .present else {
            return nil
        }
        let fps = number(dict["fps"])
        let tbr = number(dict["tbr"])
        let abr = number(dict["abr"])
        let filesize = int64Value(dict["filesize"])
        let filesizeApprox = int64Value(dict["filesize_approx"])

        let formatNote = (dict["format_note"] as? String).map(cleanText)
        let language = (dict["language"] as? String).flatMap { MediaLanguage.isValid($0) ? $0 : nil }

        var hasDRM = false
        if (dict["has_drm"] as? Bool) == true { hasDRM = true }
        if let note = formatNote?.lowercased(), note.contains("drm") { hasDRM = true }

        return MediaFormat(
            formatID: rawID,
            ext: ext,
            width: width.flatMap { $0 > 0 ? $0 : nil },
            height: height.flatMap { $0 > 0 ? $0 : nil },
            fps: fps.flatMap { $0 > 0 ? $0 : nil },
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            totalBitrate: tbr,
            audioBitrate: abr,
            fileSize: filesize.flatMap { $0 > 0 ? $0 : nil },
            fileSizeApprox: filesizeApprox.flatMap { $0 > 0 ? $0 : nil },
            formatNote: formatNote,
            language: language,
            hasDRM: hasDRM,
            trackPresence: MediaTrackPresence(video: videoState, audio: audioState),
            isHLS: ["m3u8", "m3u8_native"].contains(dict["protocol"] as? String ?? "")
        )
    }

    private static func trackState(
        rawCodec: String?,
        rawExt: String?,
        hasDimensions: Bool,
        isVideo: Bool,
        otherState: MediaTrackState
    ) -> MediaTrackState {
        if let rawCodec {
            let value = rawCodec.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { return .unknown }
            if value.lowercased() == "none" { return .absent }
            return .present
        }
        if let rawExt {
            let value = rawExt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.isEmpty { return .unknown }
            if value == "none" {
                // audio_ext=none у совмещённого видео не доказывает
                // отсутствие аудиодорожки (наблюдение Facebook).
                if !isVideo, otherState == .present { return .unknown }
                return .absent
            }
            return .present
        }
        if isVideo, hasDimensions { return .present }
        return .unknown
    }

    // MARK: - Normalization

    static func normalizedVideoCodec(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased().trimmingCharacters(in: .whitespaces),
              !raw.isEmpty, raw != "none" else {
            return nil
        }
        if raw.hasPrefix("avc") || raw.hasPrefix("h264") { return "h264" }
        if raw.hasPrefix("hev") || raw.hasPrefix("hvc") || raw.hasPrefix("h265") { return "hevc" }
        if raw.hasPrefix("av01") { return "av1" }
        if raw.hasPrefix("vp09") || raw.hasPrefix("vp9") { return "vp9" }
        if raw.hasPrefix("vp08") || raw.hasPrefix("vp8") { return "vp8" }
        if raw.hasPrefix("theora") { return "theora" }
        return raw.split(separator: ".").first.map(String.init)
    }

    static func normalizedAudioCodec(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased().trimmingCharacters(in: .whitespaces),
              !raw.isEmpty, raw != "none" else {
            return nil
        }
        if raw.hasPrefix("mp4a") { return "aac" }
        if raw.hasPrefix("opus") { return "opus" }
        if raw.hasPrefix("vorbis") { return "vorbis" }
        if raw.hasPrefix("mp3") { return "mp3" }
        if raw.hasPrefix("ac-3") { return "ac3" }
        if raw.hasPrefix("ec-3") { return "eac3" }
        if raw.hasPrefix("flac") { return "flac" }
        return raw.split(separator: ".").first.map(String.init)
    }

    static func cleanText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{0}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: return value.isFinite ? value : nil
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue.isFinite ? value.doubleValue : nil
        case let value as String: return Double(value)
        default: return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int: return value
        case let value as Double: return Int(value)
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value)
        default: return nil
        }
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        switch value {
        case let value as Int64: return value
        case let value as Int: return Int64(value)
        case let value as Double: return Int64(value)
        case let value as NSNumber: return value.int64Value
        case let value as String: return Int64(value)
        default: return nil
        }
    }
}

/// Классификация ошибок yt-dlp в понятные пользовательские сообщения.
/// Текст очищается от URL (в них могут быть временные токены) и ограничен.
enum MediaErrorClassifier {
    static func classify(
        stderr: String,
        stdout: String = "",
        platform: MediaPlatform
    ) -> MediaError {
        let text = (stderr + "\n" + stdout).lowercased()

        if text.contains("private video")
            || text.contains("login required")
            || text.contains("sign in")
            || text.contains("log in")
            || text.contains("requires authentication")
            || text.contains("use --cookies")
            || text.contains("cookies-from-browser")
            || text.contains("account credentials")
            || text.contains("this video is only available")
            || text.contains("http error 401")
            || text.contains("http error 403") {
            return .authenticationRequired(platform)
        }
        if text.contains("drm") {
            return .unavailable(L10n.t("This post is DRM-protected and cannot be downloaded."))
        }
        if text.contains("not available in your country")
            || text.contains("geo restricted")
            || text.contains("geo-restricted") {
            return .unavailable(L10n.t("This post is not available in your region."))
        }
        if text.contains("live event will begin") || text.contains("will begin in") || text.contains("premieres in") {
            return .liveUpcoming
        }
        if text.contains("requested format is not available")
            || text.contains("requested format not available")
            || text.contains("format is not available")
            || text.contains("no such format") {
            return .formatUnavailable(sanitizedMessage(stderr))
        }
        if text.contains("unsupported url") || text.contains("no video formats found") {
            return .noMedia
        }
        if text.contains("video unavailable")
            || text.contains("has been removed")
            || text.contains("has been deleted")
            || text.contains("does not exist")
            || text.contains("http error 404") {
            return .unavailable(L10n.t("This post has been removed or is unavailable."))
        }

        let message = sanitizedMessage(stderr)
        return .downloadFailed(message)
    }

    static func sanitizedMessage(_ raw: String) -> String {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let last = lines.last(where: { $0.lowercased().hasPrefix("error:") })
            ?? lines.last
            ?? ""

        var cleaned = last
        cleaned = cleaned.replacingOccurrences(
            of: #"https?://[^\s"'<>]+"#,
            with: L10n.t("<link>"),
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"(?i)(cookie|authorization|token)\s*[:=]\s*\S+"#,
            with: "$1: ***",
            options: .regularExpression
        )
        if cleaned.count > 300 {
            cleaned = String(cleaned.prefix(300)) + "…"
        }
        return cleaned
    }
}
