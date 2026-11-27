import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MediaAnalysis: Sendable {
    case video(MediaMetadata)
    case collection(MediaCollection)
}

extension MediaCollection {
    static func listingURL(for url: URL) -> URL {
        let parts = url.path.split(separator: "/")
        guard MediaPlatform.detect(from: url) == .youtube,
              (parts.count == 1 && parts[0].hasPrefix("@"))
                || (parts.count == 2 && ["channel", "user", "c"].contains(parts[0])) else { return url }
        return url.appendingPathComponent("videos")
    }

    static func parse(data: Data, source: URL, start: Int) throws -> MediaCollection? {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MediaError.metadataInvalid }
        return parse(root: root, source: source, start: start)
    }

    static func parse(root: [String: Any], source: URL, start: Int) -> MediaCollection? {
        guard let rawEntries = root["entries"] as? [Any] else { return nil }
        let title = root["title"] as? String ?? L10n.t("Untitled")
        var seen = Set<URL>()
        let items = rawEntries.prefix(pageSize).compactMap { raw -> MediaCollectionItem? in
            guard let item = raw as? [String: Any],
                  (item["has_drm"] as? Bool) != true,
                  !["private", "needs_auth", "premium_only", "subscriber_only"].contains(item["availability"] as? String ?? ""),
                  !["playlist", "multi_video"].contains(item["_type"] as? String ?? "") else { return nil }
            // A flat URL result points to the extractor's public page. A fully resolved
            // result may instead carry a signed stream in "url", so only use its webpage_url.
            let flat = ["url", "url_transparent"].contains(item["_type"] as? String ?? "")
            guard let rawURL = item["webpage_url"] as? String ?? (flat ? item["url"] as? String : nil),
                  let url = URL(string: rawURL), MediaURLPolicy.isPublicHTTPS(url),
                  MediaPlatform.detect(from: url) != nil,
                  var page = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            page.fragment = nil
            page.queryItems = page.queryItems?.filter { ["v", "id", "story_fbid", "fbid", "video"].contains($0.name) }
            if page.queryItems?.isEmpty == true { page.query = nil }
            guard let safeURL = page.url, safeURL != source, seen.insert(safeURL).inserted else { return nil }
            let name = item["title"] as? String ?? item["id"] as? String ?? L10n.t("Untitled")
            guard !["[Private video]", "[Deleted video]"].contains(name) else { return nil }
            return MediaCollectionItem(pageURL: safeURL, title: name, photoIndex: nil)
        }
        let next = rawEntries.count > pageSize ? start + pageSize : nil
        return MediaCollection(title: title, items: items, nextIndex: next)
    }
}

struct PublicPhotoPost {
    typealias Fetch = @Sendable (URL, Int) async throws -> Data

    let title: String
    let images: [URL]

    static func supports(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/")
        switch MediaPlatform.detect(from: url) {
        case .pinterest: return (parts.count == 2 && parts[0] == "pin") || url.host == "pin.it"
        case .instagram: return (2...3).contains(parts.count) && parts[parts.count - 2] == "p"
        case .tiktok: return parts.count == 3 && parts[1] == "photo"
        default: return false
        }
    }

    static func load(_ page: URL, using fetchData: Fetch = fetch) async throws -> PublicPhotoPost {
        guard supports(page) else { throw MediaError.noMedia }
        let data = try await fetchData(page, 6 * 1024 * 1024)
        return try parse(html: String(decoding: data, as: UTF8.self), page: page)
    }

    static func parse(html: String, page: URL) throws -> PublicPhotoPost {
        guard supports(page) else { throw MediaError.noMedia }
        if MediaPlatform.detect(from: page) == .tiktok {
            // The post-specific hydration record identifies the original image list.
            let pattern = #"<script\b[^>]*\bid=["']__UNIVERSAL_DATA_FOR_REHYDRATION__["'][^>]*>(.*?)</script\s*>"#
            if let match = captures(pattern, in: html).first,
               let root = try? JSONSerialization.jsonObject(with: Data(match[1].utf8)) as? [String: Any],
               let scope = root["__DEFAULT_SCOPE__"] as? [String: Any],
               let details = scope["webapp.video-detail"] as? [String: Any],
               let info = details["itemInfo"] as? [String: Any],
               let item = info["itemStruct"] as? [String: Any],
               item["id"] as? String == page.lastPathComponent,
               let post = item["imagePost"] as? [String: Any],
               let entries = post["images"] as? [[String: Any]] {
                let images = entries.compactMap { entry -> URL? in
                    let image = entry["imageURL"] as? [String: Any]
                    return (image?["urlList"] as? [String])?.compactMap(URL.init(string:)).first(where: MediaURLPolicy.isPublicHTTPS)
                }
                if !images.isEmpty { return PublicPhotoPost(title: item["desc"] as? String ?? page.lastPathComponent, images: images) }
            }
            throw MediaError.noMedia
        }
        var properties: [String: [String]] = [:]
        for tag in captures(#"<meta\b[^>]*>"#, in: html) {
            var fields: [String: String] = [:]
            for attr in captures(#"\s(property|name|content)\s*=\s*(?:"([^"]*)"|'([^']*)')"#, in: tag[0]) {
                fields[attr[1].lowercased()] = decodeHTML(attr[2].isEmpty ? attr[3] : attr[2])
            }
            if let key = fields["property"] ?? fields["name"], let value = fields["content"] {
                properties[key.lowercased(), default: []].append(value)
            }
        }
        let types = properties["og:type"]?.map { $0.lowercased() } ?? []
        let typedPhoto = types.contains(where: { ["pinterestapp:pin", "pinterest:pin", "instapp:photo", "instagram:photo"].contains($0) })
        let instagramPhoto = MediaPlatform.detect(from: page) == .instagram
            && types.contains("article") && properties["medium"]?.first?.lowercased() == "image"
            && properties["twitter:title"]?.first?.lowercased().hasSuffix("instagram photo") == true
        guard typedPhoto || instagramPhoto,
              !properties.keys.contains(where: { $0.hasPrefix("og:video") }),
              let canonical = properties["og:url"]?.first.flatMap(URL.init(string:)),
              MediaURLPolicy.isPublicHTTPS(canonical), supports(canonical),
              MediaPlatform.detect(from: page) == MediaPlatform.detect(from: canonical),
              page.host == "pin.it" || postID(page) == postID(canonical) else { throw MediaError.noMedia }
        var seen = Set<URL>()
        let urls = (properties["og:image"] ?? []).compactMap(URL.init(string:)).filter {
            MediaURLPolicy.isPublicHTTPS($0) && seen.insert($0).inserted
        }
        guard !urls.isEmpty else { throw MediaError.noMedia }
        return PublicPhotoPost(title: properties["og:title"]?.first ?? canonical.lastPathComponent, images: urls)
    }

    private static func postID(_ url: URL) -> String {
        let id = url.lastPathComponent
        if MediaPlatform.detect(from: url) == .pinterest { return id.components(separatedBy: "--").last ?? id }
        return id
    }

    private static func captures(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let text = text as NSString
        return regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)).map { match in
            (0..<match.numberOfRanges).map { i in
                match.range(at: i).location == NSNotFound ? "" : text.substring(with: match.range(at: i))
            }
        }
    }

    private static func decodeHTML(_ text: String) -> String {
        var result = text
        for (entity, value) in [("&quot;", "\""), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        return result
    }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        try await MediaURLPolicy.validatePublicHTTPS(url)
        let proxy = try await Aria2SafeProxy.start(restrictToStandardPorts: true)
        defer { proxy.stop() }
        let arguments = ["--disable", "--silent", "--fail", "--location", "--max-redirs", "5",
                         "--max-time", "45", "--max-filesize", String(limit), "--proto", "=https",
                         "--proto-redir", "=https", "--header", "Accept-Language: en", "--noproxy", "", "--proxy", proxy.proxyURL,
                         "--", url.absoluteString]
        let result = try await ProcessRunner.shared.run(
            executableURL: MediaNetworkSandbox.executableURL,
            arguments: MediaNetworkSandbox.arguments(executable: URL(fileURLWithPath: "/usr/bin/curl"),
                                                     proxyPort: proxy.port, arguments: arguments),
            timeout: 50, environment: ["PATH": "/usr/bin:/bin"], outputLimit: limit, terminateProcessTree: true
        )
        guard result.exitCode == 0, !result.timedOut, !result.stdout.isEmpty else { throw MediaError.noMedia }
        return result.stdout
    }

    static func download(page: URL, index: Int, job: DownloadJob, using fetchData: Fetch = fetch) async throws -> (URL, Int64) {
        let post = try await load(page, using: fetchData)
        guard post.images.indices.contains(index) else { throw MediaError.noMedia }
        let data = try await fetchData(post.images[index], 64 * 1024 * 1024)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source), let ext = UTType(identifier as String)?.preferredFilenameExtension,
              ["jpeg", "jpg", "png", "gif", "webp", "heic", "avif"].contains(ext) else { throw MediaError.noMedia }
        try Task.checkCancellation()
        let destination = MediaFileFinalizer.mediaDestination(job: job, actualExtension: ext == "jpeg" ? "jpg" : ext)
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".downdone-\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try Task.checkCancellation()
        try MediaFileFinalizer.move(from: temporary, to: destination, allowOverwrite: job.allowOverwrite)
        return (destination, Int64(data.count))
    }
}
