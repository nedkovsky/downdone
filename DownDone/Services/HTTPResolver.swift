import Foundation

enum HTTPResourceKind: String, Sendable, Equatable {
    case file
    case webPage
}

struct HTTPResourceInfo: Sendable {
    let finalURL: URL
    let name: String
    let size: Int64?
    let contentType: String?
    let acceptsRanges: Bool
    let kind: HTTPResourceKind
    let domain: String
    let strongETag: String?
    let lastModified: String?

    init(
        finalURL: URL,
        name: String,
        size: Int64?,
        contentType: String?,
        acceptsRanges: Bool,
        kind: HTTPResourceKind,
        domain: String,
        strongETag: String? = nil,
        lastModified: String? = nil
    ) {
        self.finalURL = finalURL
        self.name = name
        self.size = size
        self.contentType = contentType
        self.acceptsRanges = acceptsRanges
        self.kind = kind
        self.domain = domain
        self.strongETag = strongETag
        self.lastModified = lastModified
    }

    var metadata: [String: String] {
        var result: [String: String] = [
            "domain": domain,
            "acceptRanges": acceptsRanges ? "true" : "false"
        ]
        if let contentType {
            result["contentType"] = contentType
        }
        if !domain.isEmpty {
            result[DownloadIdentityEvidence.MetadataKey.originHost] = domain.lowercased()
        }
        if let strongETag {
            result[DownloadIdentityEvidence.MetadataKey.strongETag] = strongETag
        }
        if let lastModified, !lastModified.isEmpty {
            result[DownloadIdentityEvidence.MetadataKey.lastModified] = lastModified
        }
        if let size, size >= 0 {
            result[DownloadIdentityEvidence.MetadataKey.expectedTotalSize] = String(size)
        }
        return result
    }
}

enum HTTPResolverError: LocalizedError, Equatable {
    case unsupportedResource(String)
    case notFound
    case accessDenied
    case serverError(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unsupportedResource(let details):
            details.isEmpty
                ? L10n.t("This resource does not look like a downloadable file.")
                : L10n.f("This resource does not look like a downloadable file. %@", details)
        case .notFound:
            L10n.t("File not found or the link has expired.")
        case .accessDenied:
            L10n.t("The server denied access to the file.")
        case .serverError(let status):
            L10n.f("Server is temporarily unavailable (code %lld).", Int64(status))
        case .invalidResponse:
            L10n.t("The server did not provide enough information about the file.")
        }
    }
}

/// Анализирует прямую HTTP/HTTPS-ссылку без скачивания тела файла.
/// Сначала используется HEAD, затем ограниченный GET с Range.
struct HTTPResolver: LinkResolver {
    let providerID: ProviderID = .http

    private let maxRedirects: Int
    private let allowLoopbackForTesting: Bool

    init(
        maxRedirects: Int = 5,
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) {
        self.maxRedirects = max(0, maxRedirects)
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    func canResolve(_ url: URL) -> Bool {
        HTTPURLPolicy.isPotentiallyAllowed(url, allowLoopbackForTesting: allowLoopbackForTesting)
    }

    func normalize(_ url: URL) throws -> URL {
        try HTTPURLPolicy.normalizedURL(
            from: url.absoluteString,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        let info = try await analyze(url)
        let metadata = info.metadata

        switch info.kind {
        case .file:
            return ResolvedLink(
                providerID: providerID,
                originalURL: url,
                normalizedURL: try normalize(url),
                resourceType: .file,
                name: info.name,
                size: info.size,
                metadata: metadata,
                availableActions: [.download],
                payload: ["kind": "file"]
            )

        case .webPage:
            var webMetadata = metadata
            webMetadata["browserReason"] = CloudBrowserRequiredReason.htmlInsteadOfFile.rawValue
            webMetadata["browserMessage"] = CloudLinkErrorClassifier.defaultBrowserGuidance
            return ResolvedLink(
                providerID: providerID,
                originalURL: url,
                normalizedURL: try normalize(url),
                resourceType: .webPage,
                name: info.name,
                size: nil,
                metadata: webMetadata,
                availableActions: [],
                payload: [
                    "kind": "webPage",
                    "browserReason": CloudBrowserRequiredReason.htmlInsteadOfFile.rawValue
                ]
            )
        }
    }

    /// Полный анализ ссылки. `finalURL` — проверенный конечный адрес после
    /// допустимых редиректов; он используется только в памяти.
    func analyze(_ rawURL: URL) async throws -> HTTPResourceInfo {
        let startURL = try normalize(rawURL)
        try await HTTPURLPolicy.validateForRequest(
            startURL,
            allowLoopbackForTesting: allowLoopbackForTesting
        )

        let probeClient = HTTPProbeClient(allowLoopbackForTesting: allowLoopbackForTesting)

        var currentURL = startURL
        var redirectCount = 0

        while true {
            let head = try? await probeClient.probe(makeRequest(url: currentURL, method: "HEAD"))
            let response: HTTPProbeResponse
            let usedRange: Bool
            if let head {
                if shouldFallbackToGET(head.statusCode) {
                    response = try await probeClient.probe(
                        makeRequest(url: currentURL, method: "GET", range: "bytes=0-0")
                    )
                    usedRange = true
                } else {
                    response = head
                    usedRange = false
                }
            } else {
                response = try await probeClient.probe(
                    makeRequest(url: currentURL, method: "GET", range: "bytes=0-0")
                )
                usedRange = true
            }

            if (200...299).contains(response.statusCode) {
                return try classify(response, finalURL: currentURL, usedRange: usedRange)
            }
            guard (300...399).contains(response.statusCode) else {
                throw statusError(response.statusCode)
            }
            guard redirectCount < maxRedirects else {
                throw HTTPProbeError.tooManyRedirects
            }
            let next = try redirectTarget(from: response)
            try await HTTPURLPolicy.validateForRequest(next, allowLoopbackForTesting: allowLoopbackForTesting)
            currentURL = next
            redirectCount += 1
        }
    }

    // MARK: - Requests

    private func makeRequest(
        url: URL,
        method: String,
        range: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("DownDone/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // Content-Length сжатого ответа не должен становиться ожидаемым
        // размером файла: aria2 качает без gzip (--http-accept-gzip=false).
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        return request
    }

    private func redirectTarget(from response: HTTPProbeResponse) throws -> URL {
        guard let redirectURL = response.redirectURL else {
            throw HTTPProbeError.invalidResponse
        }
        return redirectURL
    }

    private func shouldFallbackToGET(_ status: Int) -> Bool {
        [400, 403, 405, 406, 501].contains(status)
    }

    private func statusError(_ status: Int) -> Error {
        switch status {
        case 401, 403, 407:
            return HTTPResolverError.accessDenied
        case 404, 410:
            return HTTPResolverError.notFound
        case 500...599:
            return HTTPResolverError.serverError(status)
        default:
            return HTTPResolverError.invalidResponse
        }
    }

    // MARK: - Classification

    private func classify(
        _ response: HTTPProbeResponse,
        finalURL: URL,
        usedRange: Bool
    ) throws -> HTTPResourceInfo {
        guard (200...299).contains(response.statusCode) else {
            throw statusError(response.statusCode)
        }

        let contentType = normalizedContentType(response.header("content-type"))
        let disposition = ContentDisposition.parse(response.header("content-disposition"))
        let isAttachment = disposition?.isAttachment == true
        let isHTML = CloudLinkErrorClassifier.isHTMLContentType(contentType)

        let size: Int64?
        if usedRange || response.statusCode == 206 {
            size = contentRangeTotal(response.header("content-range"))
                ?? parseContentLength(response.header("content-length"))
        } else {
            size = parseContentLength(response.header("content-length"))
        }

        let name = filename(
            disposition: disposition,
            finalURL: finalURL,
            contentType: contentType
        )

        let acceptRangesHeader = response.header("accept-ranges")?.lowercased() ?? ""
        let acceptsRanges = usedRange && response.statusCode == 206
            || acceptRangesHeader.contains("bytes")

        let domain = finalURL.host ?? ""
        let strongETag = DownloadIdentityEvidence.strongETag(from: response.header("etag"))
        let lastModified = DownloadIdentityEvidence.cleanedNonEmpty(response.header("last-modified"))

        if isHTML && !isAttachment {
            return HTTPResourceInfo(
                finalURL: finalURL,
                name: name,
                size: nil,
                contentType: contentType,
                acceptsRanges: acceptsRanges,
                kind: .webPage,
                domain: domain,
                strongETag: strongETag,
                lastModified: lastModified
            )
        }

        let hasFileSignal = isAttachment
            || contentType != nil
            || finalURL.pathExtension.isEmpty == false
            || size != nil

        guard hasFileSignal else {
            throw HTTPResolverError.unsupportedResource(L10n.t("The server did not report a file type."))
        }

        return HTTPResourceInfo(
            finalURL: finalURL,
            name: name,
            size: size,
            contentType: contentType,
            acceptsRanges: acceptsRanges,
            kind: .file,
            domain: domain,
            strongETag: strongETag,
            lastModified: lastModified
        )
    }

    private func normalizedContentType(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return raw
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    private func parseContentLength(_ raw: String?) -> Int64? {
        guard let raw,
              let value = Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              value >= 0 else {
            return nil
        }
        return value
    }

    private func contentRangeTotal(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        // bytes 0-0/12345
        guard let slash = raw.lastIndex(of: "/") else { return nil }
        let total = raw[raw.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard total != "*", let value = Int64(total), value >= 0 else { return nil }
        return value
    }

    private func filename(
        disposition: ContentDisposition?,
        finalURL: URL,
        contentType: String?
    ) -> String {
        let candidates = [
            disposition?.filenameStar,
            disposition?.filename,
            finalURL.lastPathComponent.removingPercentEncoding,
            finalURL.lastPathComponent
        ]

        for candidate in candidates {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "/", trimmed != "." else { continue }
            let safe = PublicURLPolicy.safeLocalName(trimmed)
            if !safe.isEmpty {
                return safe
            }
        }

        let fallbackExtension: String
        switch contentType {
        case "video/mp4": fallbackExtension = ".mp4"
        case "audio/mpeg": fallbackExtension = ".mp3"
        case "application/pdf": fallbackExtension = ".pdf"
        case "image/jpeg": fallbackExtension = ".jpg"
        case "image/png": fallbackExtension = ".png"
        default: fallbackExtension = ""
        }
        return "download\(fallbackExtension)"
    }
}

struct ContentDisposition: Sendable {
    let type: String?
    let filename: String?
    let filenameStar: String?

    var isAttachment: Bool {
        type?.lowercased() == "attachment"
    }

    static func parse(_ raw: String?) -> ContentDisposition? {
        guard let raw, !raw.isEmpty else { return nil }

        var parameters: [String: String] = [:]
        for component in splitParameters(raw) {
            guard let equals = component.firstIndex(of: "=") else { continue }
            let key = String(component[..<equals])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let value = String(component[component.index(after: equals)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            parameters[key] = value
        }

        let type = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        return ContentDisposition(
            type: type,
            filename: decodeFilename(parameters["filename"]),
            filenameStar: decodeExtendedFilename(parameters["filename*"])
        )
    }

    private static func splitParameters(_ raw: String) -> [String] {
        var components: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for character in raw.drop(while: { $0 != ";" }).dropFirst() {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\" && inQuotes {
                escaped = true
                current.append(character)
                continue
            }
            if character == "\"" {
                inQuotes.toggle()
                current.append(character)
                continue
            }
            if character == ";" && !inQuotes {
                components.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty {
            components.append(current)
        }
        return components
    }

    private static func decodeExtendedFilename(_ raw: String?) -> String? {
        guard var value = unquote(raw) else { return nil }
        if let firstQuote = value.firstIndex(of: "'"),
           let secondQuote = value[value.index(after: firstQuote)...].firstIndex(of: "'") {
            value = String(value[value.index(after: secondQuote)...])
        }
        return decodePercentEncoded(value) ?? value
    }

    private static func decodeFilename(_ raw: String?) -> String? {
        guard let raw = unquote(raw) else { return nil }
        if let decoded = decodePercentEncoded(raw) {
            return decoded
        }
        if let decoded = decodeRFC2047(raw) {
            return decoded
        }
        return raw
    }

    private static func unquote(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value.removeFirst()
            value.removeLast()
            value = value.replacingOccurrences(of: "\\\"", with: "\"")
            value = value.replacingOccurrences(of: "\\\\", with: "\\")
        }
        return value
    }

    private static func decodePercentEncoded(_ value: String) -> String? {
        guard value.contains("%") else { return nil }
        return value.removingPercentEncoding
    }

    private static func decodeRFC2047(_ value: String) -> String? {
        // =?UTF-8?B?0J/RgNC40LzQtdGALnBkZg==?=
        guard value.hasPrefix("=?"),
              let charsetEnd = value.range(of: "?")?.upperBound,
              let encodingEnd = value[charsetEnd...].range(of: "?")?.lowerBound,
              let payloadEnd = value.range(of: "?=")?.lowerBound else {
            return nil
        }

        let charset = String(value[value.index(value.startIndex, offsetBy: 2)..<charsetEnd])
            .trimmingCharacters(in: CharacterSet(charactersIn: "?"))
            .lowercased()
        let encoding = String(value[charsetEnd..<encodingEnd]).uppercased()
        let payloadStart = value.index(after: encodingEnd)
        let payload = String(value[payloadStart..<payloadEnd])

        if encoding == "B", let data = Data(base64Encoded: payload) {
            return String(data: data, encoding: charset.contains("utf") ? .utf8 : .isoLatin1)
        }
        if encoding == "Q" {
            let replaced = payload
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "=20", with: " ")
            return decodePercentEncoded(replaced)
        }
        return nil
    }
}
