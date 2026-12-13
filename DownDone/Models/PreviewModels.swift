import Foundation

/// Central limits and policy constants for Cloud Preview and remote range readers.
enum PreviewConstants {
    static let maxAutoImageBytes: Int64 = 25 * 1024 * 1024
    static let maxAutoPdfBytes: Int64 = 50 * 1024 * 1024
    static let maxPreviewDimension: Int = 2560
    static let maxDiskCacheBytes: Int64 = 500 * 1024 * 1024
    static let maxConcurrentRequests: Int = 2
    static let prefetchRadius: Int = 1
    static let partialReadBudgetBytes: Int = 512 * 1024
    static let maxEmbeddedReadBytes: Int64 = 2 * 1024 * 1024
    static let maxProviderThumbnailBytes: Int = 12 * 1024 * 1024
    static let maxSourceImagePixels: Int = 64_000_000
}

enum PreviewMediaKind: String, Codable, Sendable, Equatable {
    case image
    case rawImage
    case pdf
}

enum PreviewFormat: String, Codable, Sendable, Equatable, CaseIterable {
    case jpeg
    case png
    case webp
    case gif
    case heic
    case heif
    case tiff
    case pdf
    case raw

    var kind: PreviewMediaKind {
        switch self {
        case .pdf:
            return .pdf
        case .raw:
            return .rawImage
        case .jpeg, .png, .webp, .gif, .heic, .heif, .tiff:
            return .image
        }
    }

    var maxAutoLoadBytes: Int64 {
        switch kind {
        case .pdf:
            return PreviewConstants.maxAutoPdfBytes
        case .image, .rawImage:
            return PreviewConstants.maxAutoImageBytes
        }
    }

    var mimeType: String {
        switch self {
        case .jpeg: return "image/jpeg"
        case .png: return "image/png"
        case .webp: return "image/webp"
        case .gif: return "image/gif"
        case .heic: return "image/heic"
        case .heif: return "image/heif"
        case .tiff: return "image/tiff"
        case .pdf: return "application/pdf"
        case .raw: return "image/x-raw"
        }
    }

    private static let extensionMap: [String: PreviewFormat] = [
        "jpg": .jpeg,
        "jpeg": .jpeg,
        "jpe": .jpeg,
        "jfif": .jpeg,
        "png": .png,
        "webp": .webp,
        "gif": .gif,
        "heic": .heic,
        "heif": .heif,
        "hif": .heif,
        "tif": .tiff,
        "tiff": .tiff,
        "pdf": .pdf,
        "cr2": .raw,
        "cr3": .raw,
        "nef": .raw,
        "arw": .raw,
        "dng": .raw,
        "raf": .raw,
        "rw2": .raw,
        "orf": .raw,
        "pef": .raw,
        "srw": .raw,
        "sr2": .raw
    ]

    static func from(fileName: String, mimeType: String? = nil) -> PreviewFormat? {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        if let matched = extensionMap[ext] {
            return matched
        }
        guard let mime = mimeType?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        switch mime {
        case "image/jpeg", "image/jpg": return .jpeg
        case "image/png": return .png
        case "image/webp": return .webp
        case "image/gif": return .gif
        case "image/heic": return .heic
        case "image/heif": return .heif
        case "image/tiff": return .tiff
        case "application/pdf": return .pdf
        default:
            if mime.hasPrefix("image/x-") && (mime.contains("raw") || mime.contains("dng") || mime.contains("nef") || mime.contains("cr2")) {
                return .raw
            }
            return nil
        }
    }

    static func isSupported(fileName: String, mimeType: String? = nil) -> Bool {
        from(fileName: fileName, mimeType: mimeType) != nil
    }

    /// Sniffs actual file magic bytes to validate downloaded preview payloads.
    static func sniff(data: Data) -> PreviewFormat? {
        guard data.count >= 4 else { return nil }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = raw.count

            // JPEG: FF D8 FF
            if count >= 3 && ptr[0] == 0xFF && ptr[1] == 0xD8 && ptr[2] == 0xFF {
                return .jpeg
            }
            // PNG: 89 50 4E 47 0D 0A 1A 0A
            if count >= 8
                && ptr[0] == 0x89 && ptr[1] == 0x50 && ptr[2] == 0x4E && ptr[3] == 0x47
                && ptr[4] == 0x0D && ptr[5] == 0x0A && ptr[6] == 0x1A && ptr[7] == 0x0A {
                return .png
            }
            // GIF: GIF87a / GIF89a
            if count >= 6
                && ptr[0] == 0x47 && ptr[1] == 0x49 && ptr[2] == 0x46 && ptr[3] == 0x38
                && (ptr[4] == 0x37 || ptr[4] == 0x39) && ptr[5] == 0x61 {
                return .gif
            }
            // WebP: RIFF .... WEBP
            if count >= 12
                && ptr[0] == 0x52 && ptr[1] == 0x49 && ptr[2] == 0x46 && ptr[3] == 0x46
                && ptr[8] == 0x57 && ptr[9] == 0x45 && ptr[10] == 0x42 && ptr[11] == 0x50 {
                return .webp
            }
            // PDF: %PDF- (allow optional UTF-8 BOM / leading whitespace in first 128 bytes)
            let pdfPrefixLimit = min(count, 128)
            var idx = 0
            if count >= 3 && ptr[0] == 0xEF && ptr[1] == 0xBB && ptr[2] == 0xBF {
                idx = 3
            }
            while idx < pdfPrefixLimit && (ptr[idx] == 0x20 || ptr[idx] == 0x09 || ptr[idx] == 0x0A || ptr[idx] == 0x0D) {
                idx += 1
            }
            if idx + 5 <= count
                && ptr[idx] == 0x25 && ptr[idx + 1] == 0x50 && ptr[idx + 2] == 0x44
                && ptr[idx + 3] == 0x46 && ptr[idx + 4] == 0x2D {
                return .pdf
            }
            // Fujifilm RAF
            if count >= 15 {
                let rafMagic: [UInt8] = Array("FUJIFILMCCD-RAW".utf8)
                var matches = true
                for i in 0..<rafMagic.count where ptr[i] != rafMagic[i] {
                    matches = false
                    break
                }
                if matches { return .raw }
            }
            // ISO BMFF (HEIC / HEIF / CR3): offset 4 == "ftyp"
            if count >= 12
                && ptr[4] == 0x66 && ptr[5] == 0x74 && ptr[6] == 0x79 && ptr[7] == 0x70 {
                let brand = String(bytes: [ptr[8], ptr[9], ptr[10], ptr[11]], encoding: .ascii) ?? ""
                switch brand {
                case "heic", "heix", "hevc", "hevx":
                    return .heic
                case "mif1", "msf1":
                    return .heif
                case "crx ":
                    return .raw
                default:
                    break
                }
            }
            // TIFF / TIFF-based RAW
            if count >= 4 {
                let leTIFF = ptr[0] == 0x49 && ptr[1] == 0x49 && ptr[2] == 0x2A && ptr[3] == 0x00
                let beTIFF = ptr[0] == 0x4D && ptr[1] == 0x4D && ptr[2] == 0x00 && ptr[3] == 0x2A
                let orfMagic = ptr[0] == 0x49 && ptr[1] == 0x49 && ptr[2] == 0x52 && ptr[3] == 0x4F
                let rw2Magic = ptr[0] == 0x49 && ptr[1] == 0x49 && ptr[2] == 0x55 && ptr[3] == 0x00
                if orfMagic || rw2Magic {
                    return .raw
                }
                if leTIFF || beTIFF {
                    // Canon CR2 has "CR" at offset 8-9
                    if count >= 10 && ptr[8] == 0x43 && ptr[9] == 0x52 {
                        return .raw
                    }
                    return .tiff
                }
            }
            return nil
        }
    }

    static func isActualFormatSafe(data: Data, expectedKind: PreviewMediaKind) -> Bool {
        guard let detected = sniff(data: data) else { return false }
        switch expectedKind {
        case .pdf:
            return detected == .pdf
        case .image:
            return detected.kind == .image
        case .rawImage:
            return detected.kind == .image || detected.kind == .rawImage
        }
    }
}

enum RemoteFileTarget: Sendable, Equatable {
    case cloud(
        accountID: String,
        providerID: ProviderID,
        remoteName: String,
        path: String,
        itemID: String? = nil,
        knownSize: Int64? = nil,
        knownModified: Date? = nil
    )
    case iCloud(
        accountID: String,
        rootURL: URL,
        relativePath: String,
        knownSize: Int64? = nil,
        knownModified: Date? = nil
    )
    case local(
        url: URL,
        accountID: String = "local",
        knownSize: Int64? = nil,
        knownModified: Date? = nil
    )
    case http(
        url: URL,
        accountID: String = "http",
        headers: [String: String] = [:],
        allowLoopbackForTesting: Bool = false
    )

    var providerKey: String {
        switch self {
        case .cloud(_, let providerID, _, _, _, _, _): return providerID.rawValue
        case .iCloud: return ProviderID.iCloudDrive.rawValue
        case .local: return "local"
        case .http: return "http"
        }
    }

    var accountKey: String {
        switch self {
        case .cloud(let accountID, _, _, _, _, _, _): return accountID
        case .iCloud(let accountID, _, _, _, _): return accountID
        case .local(_, let accountID, _, _): return accountID
        case .http(_, let accountID, _, _): return accountID
        }
    }

    var normalizedPath: String {
        switch self {
        case .cloud(_, _, _, let path, _, _, _):
            return path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        case .iCloud(_, _, let relativePath, _, _):
            return relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        case .local(let url, _, _, _):
            return url.standardizedFileURL.path
        case .http(let url, _, _, _):
            return url.absoluteString
        }
    }

    var supportsProviderThumbnail: Bool {
        switch self {
        case .cloud(_, let providerID, _, _, _, _, _):
            switch providerID {
            case .yandexDisk, .googleDrive, .dropbox, .oneDrive:
                return true
            default:
                return false
            }
        case .iCloud, .local, .http:
            return false
        }
    }
}

enum RangeSupportState: String, Codable, Sendable, Equatable {
    case confirmed
    case unsupported
    case unknown
}

enum RemoteVersionTokenKind: String, Codable, Sendable, Equatable {
    case strongETag
    case revisionID
    case contentHash
    case localInodeMtime
    case compositeStrong
    case weakOrFallback
    case none
}

struct RemoteVersionToken: Codable, Sendable, Equatable, Hashable {
    let kind: RemoteVersionTokenKind
    let value: String

    static let empty = RemoteVersionToken(kind: .none, value: "")

    var isStrong: Bool {
        kind != .weakOrFallback
            && kind != .none
            && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func matches(_ other: RemoteVersionToken) -> Bool {
        guard isStrong, other.isStrong else { return false }
        return value == other.value
    }

    static func strongETag(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isWeakETag(trimmed) else {
            return .weakOrFallback(trimmed)
        }
        return RemoteVersionToken(kind: .strongETag, value: trimmed)
    }

    static func revisionID(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return RemoteVersionToken(kind: .revisionID, value: trimmed)
    }

    static func contentHash(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return RemoteVersionToken(kind: .contentHash, value: trimmed)
    }

    static func localInodeMtime(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return RemoteVersionToken(kind: .localInodeMtime, value: trimmed)
    }

    static func compositeStrong(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return RemoteVersionToken(kind: .compositeStrong, value: trimmed)
    }

    static func weakOrFallback(_ raw: String) -> RemoteVersionToken {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        return RemoteVersionToken(kind: .weakOrFallback, value: trimmed)
    }

    static func isWeakETag(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/")
    }

    static func fromHTTPHeaders(etag: String?, lastModified: String?, size: Int64?) -> RemoteVersionToken {
        if let etag {
            let trimmed = etag.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !isWeakETag(trimmed) {
                return .strongETag("etag=\(trimmed)")
            }
            var weakParts: [String] = []
            if !trimmed.isEmpty { weakParts.append("etag=\(trimmed)") }
            if let lastModified, !lastModified.isEmpty { weakParts.append("lm=\(lastModified)") }
            if let size { weakParts.append("s=\(size)") }
            return weakParts.isEmpty ? .weakOrFallback("http") : .weakOrFallback(weakParts.joined(separator: ";"))
        }
        var weakParts: [String] = []
        if let lastModified, !lastModified.isEmpty { weakParts.append("lm=\(lastModified)") }
        if let size { weakParts.append("s=\(size)") }
        return weakParts.isEmpty ? .weakOrFallback("http") : .weakOrFallback(weakParts.joined(separator: ";"))
    }

    static func fromRcloneMetadata(
        hashes: [String: String],
        id: String?,
        modified: Date?,
        size: Int64?
    ) -> RemoteVersionToken {
        var strongParts: [String] = []
        if !hashes.isEmpty {
            let sorted = hashes.keys.sorted().compactMap { key -> String? in
                guard let val = hashes[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else {
                    return nil
                }
                return "\(key)=\(val)"
            }
            strongParts.append(contentsOf: sorted)
        }
        if !strongParts.isEmpty {
            if let size { strongParts.append("s=\(size)") }
            return strongParts.count == 1
                ? .contentHash(strongParts[0])
                : .compositeStrong(strongParts.joined(separator: ";"))
        }
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
           let modified, let size {
            let modMs = Int64(modified.timeIntervalSince1970 * 1000)
            return .compositeStrong("id=\(id);m=\(modMs);s=\(size)")
        }
        var weakParts: [String] = []
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            weakParts.append("id=\(id)")
        }
        if let modified {
            weakParts.append("m=\(Int64(modified.timeIntervalSince1970 * 1000))")
        }
        if let size {
            weakParts.append("s=\(size)")
        }
        return weakParts.isEmpty ? .weakOrFallback("cloud") : .weakOrFallback(weakParts.joined(separator: ";"))
    }
}

struct RemoteSourceCapabilities: Sendable, Equatable {
    let exactSize: Int64?
    let rangeSupport: RangeSupportState
    let tailReadSupported: Bool
    let versionToken: RemoteVersionToken
    let efficiencyVerified: Bool
    let reason: String?

    var supportsSelectiveArchiveRead: Bool {
        exactSize != nil
            && rangeSupport == .confirmed
            && tailReadSupported
            && versionToken.isStrong
            && efficiencyVerified
    }
}

struct RemoteFileMetadata: Sendable, Equatable {
    let size: Int64?
    let rangeSupport: RangeSupportState
    let supportsRange: Bool
    let versionID: String
    let versionToken: RemoteVersionToken
    let capabilities: RemoteSourceCapabilities
    let supportsProviderThumbnail: Bool
    let isEvictedPlaceholder: Bool
    let providerFileID: String?
    let mimeType: String?
    let modified: Date?

    init(
        size: Int64?,
        supportsRange: Bool,
        versionID: String,
        supportsProviderThumbnail: Bool,
        isEvictedPlaceholder: Bool,
        providerFileID: String?,
        mimeType: String?,
        modified: Date?,
        rangeSupport: RangeSupportState? = nil,
        versionToken: RemoteVersionToken? = nil,
        tailReadSupported: Bool? = nil,
        efficiencyVerified: Bool? = nil,
        capabilityReason: String? = nil
    ) {
        let resolvedRange: RangeSupportState = rangeSupport ?? (supportsRange ? .confirmed : .unknown)
        let resolvedToken: RemoteVersionToken = versionToken ?? .weakOrFallback(versionID)
        let resolvedTail = tailReadSupported ?? (resolvedRange == .confirmed)
        let resolvedEfficiency = efficiencyVerified ?? false
        self.size = size
        self.rangeSupport = resolvedRange
        self.supportsRange = (resolvedRange == .confirmed)
        self.versionID = resolvedToken.value.isEmpty ? versionID : resolvedToken.value
        self.versionToken = resolvedToken
        self.capabilities = RemoteSourceCapabilities(
            exactSize: size,
            rangeSupport: resolvedRange,
            tailReadSupported: resolvedTail,
            versionToken: resolvedToken,
            efficiencyVerified: resolvedEfficiency,
            reason: capabilityReason
        )
        self.supportsProviderThumbnail = supportsProviderThumbnail
        self.isEvictedPlaceholder = isEvictedPlaceholder
        self.providerFileID = providerFileID
        self.mimeType = mimeType
        self.modified = modified
    }

    var actualBytesTracked: Int64 { 0 }
}

struct RemoteReadResult: Sendable {
    let data: Data
    let range: ClosedRange<Int64>?
    let bytesTransferred: Int64
    let totalSize: Int64?
    let versionID: String
    let versionToken: RemoteVersionToken

    init(
        data: Data,
        range: ClosedRange<Int64>?,
        bytesTransferred: Int64,
        totalSize: Int64?,
        versionID: String,
        versionToken: RemoteVersionToken? = nil
    ) {
        self.data = data
        self.range = range
        self.bytesTransferred = bytesTransferred
        self.totalSize = totalSize
        self.versionID = versionID
        self.versionToken = versionToken ?? .weakOrFallback(versionID)
    }
}

struct TransferMetrics: Sendable, Equatable {
    var requestsCount: Int = 0
    var bytesTransferred: Int64 = 0
    var rangeBytesRequested: Int64 = 0
}

enum PreviewSourceTier: String, Codable, Sendable, Equatable {
    case cache
    case providerThumbnail
    case embeddedThumbnail
    case partialRead
    case fullDownload
    case localDirect
}

enum PreviewError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case fileTooLarge(size: Int64, limit: Int64)
    case rangeIgnoredFullResponse
    case invalidContentRange(String)
    case truncatedResponse(expected: Int, actual: Int)
    case versionMismatch(expected: String, actual: String)
    case rangeUnsupported(String)
    case readLimitExceeded(Int64)
    case corruptedFile(String)
    case passwordProtected
    case evictedPlaceholder(size: Int64?)
    case offlineOrUnavailable(String)
    case authorizationRequired(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let name):
            return L10n.f("Preview is not available for “%@”.", name)
        case .fileTooLarge(let size, _):
            return L10n.f("File size (%@) exceeds automatic preview limit.", FileSizeFormatter.string(for: size))
        case .rangeIgnoredFullResponse:
            return L10n.t("The server ignored the range request and tried to send the full file.")
        case .invalidContentRange(let header):
            return header.isEmpty
                ? L10n.t("The server returned an invalid byte range header.")
                : L10n.f("The server returned an invalid byte range (%@).", header)
        case .truncatedResponse(let expected, let actual):
            return L10n.f("The server returned fewer bytes than requested (%@ of %@).", FileSizeFormatter.string(for: Int64(actual)), FileSizeFormatter.string(for: Int64(expected)))
        case .versionMismatch:
            return L10n.t("The file changed in cloud storage. Refresh it and try again.")
        case .rangeUnsupported(let reason):
            return reason.isEmpty ? L10n.t("This storage does not support verified partial reads.") : reason
        case .readLimitExceeded(let limit):
            return L10n.f("Preview read exceeded the %@ safety limit.", FileSizeFormatter.string(for: limit))
        case .corruptedFile(let details):
            return details.isEmpty ? L10n.t("The file appears corrupted and cannot be previewed.") : details
        case .passwordProtected:
            return L10n.t("This PDF document is password-protected.")
        case .evictedPlaceholder:
            return L10n.t("This iCloud Drive file is stored only in the cloud and requires download to preview.")
        case .offlineOrUnavailable(let details):
            return details.isEmpty ? L10n.t("File is unavailable. Check your connection and try again.") : details
        case .authorizationRequired(let details):
            return details.isEmpty ? L10n.t("Authorization is required. Check your account in Settings.") : details
        case .cancelled:
            return L10n.t("Preview cancelled.")
        }
    }
}
