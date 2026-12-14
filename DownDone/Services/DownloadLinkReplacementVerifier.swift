import CryptoKit
import Foundation

/// Format of any local partial file detected for an interrupted or paused job.
enum PartialFormatKind: String, Codable, Sendable, Equatable {
    case none
    case contiguousPart
    case aria2Control
    case directFile
    case archiveStaging
}

/// Safe, non-secret provenance & cryptographic identity evidence stored on a job.
/// Persisted in `DownloadJob.metadata` for full schema compatibility with existing history.
struct DownloadIdentityEvidence: Codable, Sendable, Equatable {
    static let currentVersion = 1

    enum MetadataKey {
        static let version = "identityEvidenceVersion"
        static let providerID = "identityProviderID"
        static let providerObjectID = "identityProviderObjectID"
        static let providerRevision = "identityProviderRevision"
        static let contentSHA256 = "sha256"
        static let originHost = "identityOriginHost"
        static let canonicalURL = "identityCanonicalURL"
        static let strongETag = "identityStrongETag"
        static let lastModified = "identityLastModified"
        static let expectedTotalSize = "identityExpectedSize"
        static let engineKind = "identityEngineKind"
        static let partialFormat = "identityPartialFormat"
        static let localPrefixLength = "identityLocalPrefixLength"
        static let localPrefixSHA256 = "identityLocalPrefixSHA256"
    }

    var version: Int = currentVersion
    var providerID: ProviderID?
    var providerObjectID: String?
    var providerRevision: String?
    var contentSHA256: String?
    var originHost: String?
    var canonicalURL: String?
    var strongETag: String?
    var lastModified: String?
    var expectedTotalSize: Int64?
    var engineKind: DownloadEngineKind?
    var partialFormat: PartialFormatKind = .none
    var localPrefixLength: Int64 = 0
    var localPrefixSHA256: String?

    /// True if the job carries neither provider identity nor content/origin validator proof (e.g. legacy job).
    var isLegacyWithoutProof: Bool {
        providerObjectID == nil
            && contentSHA256 == nil
            && strongETag == nil
            && localPrefixSHA256 == nil
    }

    /// Strong conditional header candidate for HTTP `If-Range`.
    var ifRangeValidator: String? {
        if let strongETag = Self.strongETag(from: strongETag) {
            return strongETag
        }
        if let lastModified, !lastModified.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return lastModified.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    func applying(to metadata: [String: String]) -> [String: String] {
        var updated = metadata
        updated[MetadataKey.version] = String(version)
        if let providerID {
            updated[MetadataKey.providerID] = providerID.rawValue
        }
        if let providerObjectID = Self.cleanedNonEmpty(providerObjectID) {
            updated[MetadataKey.providerObjectID] = providerObjectID
        }
        if let providerRevision = Self.cleanedNonEmpty(providerRevision) {
            updated[MetadataKey.providerRevision] = providerRevision
        }
        if let sha = Self.normalizedSHA256(contentSHA256) {
            updated[MetadataKey.contentSHA256] = sha
        }
        if let originHost = Self.cleanedNonEmpty(originHost)?.lowercased() {
            updated[MetadataKey.originHost] = originHost
        }
        if let canonicalURL = Self.cleanedNonEmpty(canonicalURL) {
            updated[MetadataKey.canonicalURL] = canonicalURL
        }
        if let strongETag = Self.strongETag(from: strongETag) {
            updated[MetadataKey.strongETag] = strongETag
        }
        if let lastModified = Self.cleanedNonEmpty(lastModified) {
            updated[MetadataKey.lastModified] = lastModified
        }
        if let expectedTotalSize, expectedTotalSize >= 0 {
            updated[MetadataKey.expectedTotalSize] = String(expectedTotalSize)
        }
        if let engineKind {
            updated[MetadataKey.engineKind] = engineKind.rawValue
        }
        updated[MetadataKey.partialFormat] = partialFormat.rawValue
        if localPrefixLength >= 0 {
            updated[MetadataKey.localPrefixLength] = String(localPrefixLength)
        }
        if let localPrefixSHA256 = Self.normalizedSHA256(localPrefixSHA256) {
            updated[MetadataKey.localPrefixSHA256] = localPrefixSHA256
        }
        return updated
    }

    static func fromMetadata(_ metadata: [String: String], job: DownloadJob? = nil) -> DownloadIdentityEvidence {
        let providerRaw = cleanedNonEmpty(metadata[MetadataKey.providerID])
        let providerID = providerRaw.map(ProviderID.init(rawValue:)) ?? job?.providerID
        let engineRaw = cleanedNonEmpty(metadata[MetadataKey.engineKind])
        let engineKind = engineRaw.flatMap(DownloadEngineKind.init(rawValue:)) ?? job?.engineID
        let format = cleanedNonEmpty(metadata[MetadataKey.partialFormat])
            .flatMap(PartialFormatKind.init(rawValue:)) ?? .none
        let expectedSize = cleanedNonEmpty(metadata[MetadataKey.expectedTotalSize])
            .flatMap(Int64.init) ?? job?.expectedSize ?? job?.totalBytes
        let prefixLen = cleanedNonEmpty(metadata[MetadataKey.localPrefixLength])
            .flatMap(Int64.init) ?? 0

        let fallbackCanonicalURL: String? = {
            if let explicit = cleanedNonEmpty(metadata[MetadataKey.canonicalURL]) {
                return explicit
            }
            if let source = cleanedNonEmpty(metadata["sourcePage"]) ?? job?.sourcePath,
               let parsed = URL(string: source) {
                return sanitizeIdentityURL(parsed)
            }
            return nil
        }()

        let fallbackHost: String? = {
            if let explicit = cleanedNonEmpty(metadata[MetadataKey.originHost])?.lowercased() {
                return explicit
            }
            if let canonical = fallbackCanonicalURL, let parsed = URL(string: canonical) {
                return parsed.host?.lowercased()
            }
            return nil
        }()

        return DownloadIdentityEvidence(
            version: cleanedNonEmpty(metadata[MetadataKey.version]).flatMap(Int.init) ?? currentVersion,
            providerID: providerID,
            providerObjectID: cleanedNonEmpty(metadata[MetadataKey.providerObjectID]),
            providerRevision: cleanedNonEmpty(metadata[MetadataKey.providerRevision]),
            contentSHA256: normalizedSHA256(metadata[MetadataKey.contentSHA256]),
            originHost: fallbackHost,
            canonicalURL: fallbackCanonicalURL,
            strongETag: strongETag(from: metadata[MetadataKey.strongETag]),
            lastModified: cleanedNonEmpty(metadata[MetadataKey.lastModified]),
            expectedTotalSize: expectedSize,
            engineKind: engineKind,
            partialFormat: format,
            localPrefixLength: max(0, prefixLen),
            localPrefixSHA256: normalizedSHA256(metadata[MetadataKey.localPrefixSHA256])
        )
    }

    /// Strips secrets, credentials, fragments, and signed/volatile query parameters while preserving
    /// stable resource identifiers (`id`, `resourcekey`, `rlkey`).
    static func sanitizeIdentityURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        if let queryItems = components.queryItems, !queryItems.isEmpty {
            let safeKeys: Set<String> = ["id", "resourcekey", "rlkey"]
            let filtered = queryItems.filter { item in
                let lower = item.name.lowercased()
                return safeKeys.contains(lower)
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        if let normalized = components.string {
            return normalized
        }
        return url.absoluteString
    }

    static func strongETag(from raw: String?) -> String? {
        guard let trimmed = cleanedNonEmpty(raw) else { return nil }
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            return nil
        }
        return trimmed
    }

    static func normalizedSHA256(_ raw: String?) -> String? {
        guard let cleaned = cleanedNonEmpty(raw)?.lowercased() else { return nil }
        guard cleaned.count == 64,
              cleaned.unicodeScalars.allSatisfy({
                  ("0"..."9").contains($0) || ("a"..."f").contains($0)
              }) else {
            return nil
        }
        return cleaned
    }

    static func cleanedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Parsed aria2 v1 control file summary used to verify contiguous prefix safety.
struct Aria2ControlStateSummary: Sendable, Equatable {
    let version: UInt16
    let pieceLength: UInt32
    let totalLength: UInt64
    let uploadLength: UInt64
    let bitfield: [UInt8]
    let numInFlightPieces: UInt32
    let hasSparseHoles: Bool
    let contiguousCompletedPieces: Int
    let contiguousByteLength: Int64

    static func parse(data: Data) -> Aria2ControlStateSummary? {
        guard data.count >= 34 else { return nil }
        var offset = 0

        func readUInt16BE() -> UInt16? {
            guard offset + 2 <= data.count else { return nil }
            let value = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
            offset += 2
            return value
        }

        func readUInt32BE() -> UInt32? {
            guard offset + 4 <= data.count else { return nil }
            let value = (UInt32(data[offset]) << 24)
                | (UInt32(data[offset + 1]) << 16)
                | (UInt32(data[offset + 2]) << 8)
                | UInt32(data[offset + 3])
            offset += 4
            return value
        }

        func readUInt64BE() -> UInt64? {
            guard offset + 8 <= data.count else { return nil }
            var value: UInt64 = 0
            for idx in 0..<8 {
                value = (value << 8) | UInt64(data[offset + idx])
            }
            offset += 8
            return value
        }

        guard let version = readUInt16BE(), version == 1 else { return nil }
        guard readUInt32BE() != nil else { return nil } // ext flags
        guard let infoHashLen = readUInt32BE(), infoHashLen <= 4096 else { return nil }
        guard offset + Int(infoHashLen) <= data.count else { return nil }
        offset += Int(infoHashLen)

        guard let pieceLength = readUInt32BE(), pieceLength > 0 else { return nil }
        guard let totalLength = readUInt64BE() else { return nil }
        guard let uploadLength = readUInt64BE() else { return nil }
        guard let bitfieldLen = readUInt32BE(), bitfieldLen <= 16 * 1024 * 1024 else { return nil }
        guard offset + Int(bitfieldLen) <= data.count else { return nil }
        let bitfield = [UInt8](data[offset..<(offset + Int(bitfieldLen))])
        offset += Int(bitfieldLen)

        guard let numInFlightPieces = readUInt32BE() else { return nil }

        let totalPieces64: UInt64
        if totalLength == 0 {
            totalPieces64 = 0
        } else {
            totalPieces64 = (totalLength + UInt64(pieceLength) - 1) / UInt64(pieceLength)
        }
        guard totalPieces64 <= UInt64(bitfield.count) * 8,
              totalPieces64 <= UInt64(Int.max) else {
            return nil
        }

        let totalPieces = Int(totalPieces64)
        var contiguousPieces = 0
        var sawZero = false
        var hasSparseHoles = false

        for pieceIndex in 0..<totalPieces {
            let byteIndex = pieceIndex / 8
            let bitMask: UInt8 = UInt8(0x80 >> (pieceIndex % 8))
            let isSet = (bitfield[byteIndex] & bitMask) != 0
            if isSet {
                if sawZero {
                    hasSparseHoles = true
                } else {
                    contiguousPieces += 1
                }
            } else {
                sawZero = true
            }
        }

        let rawContiguous = UInt64(contiguousPieces) * UInt64(pieceLength)
        let clampedBytes = min(rawContiguous, totalLength)
        guard clampedBytes <= UInt64(Int64.max) else { return nil }

        return Aria2ControlStateSummary(
            version: version,
            pieceLength: pieceLength,
            totalLength: totalLength,
            uploadLength: uploadLength,
            bitfield: bitfield,
            numInFlightPieces: numInFlightPieces,
            hasSparseHoles: hasSparseHoles,
            contiguousCompletedPieces: contiguousPieces,
            contiguousByteLength: Int64(clampedBytes)
        )
    }
}

/// Inspection result of on-disk partial files and sidecars for an interrupted job.
struct LocalPartialInspection: Sendable, Equatable {
    let partialURL: URL?
    let sidecarURL: URL?
    let aria2StateURL: URL?
    let format: PartialFormatKind
    let confirmedPrefixLength: Int64
    let prefixSHA256: String?
    let sidecarIdentityMatches: Bool
    let sidecarETag: String?
    let sidecarLastModified: String?
    let incompatibleReason: String?

    static func inspect(job: DownloadJob, computePrefixHash: Bool = true) throws -> LocalPartialInspection {
        let fm = FileManager.default
        let dest = job.destinationURL
        let destExists = fm.fileExists(atPath: dest.path)
        let aria2State = URL(fileURLWithPath: dest.path + ".aria2")
        let aria2Exists = fm.fileExists(atPath: aria2State.path)
        let httpSidecar = dest
            .deletingLastPathComponent()
            .appendingPathComponent(".\(dest.lastPathComponent).downdone-http.json")

        let publicPartPrimary = dest
            .deletingLastPathComponent()
            .appendingPathComponent(".\(dest.lastPathComponent).downdone-part")
        let publicPartAlt = dest
            .deletingLastPathComponent()
            .appendingPathComponent(".\(dest.lastPathComponent).downdone.part")
        let chosenPublicPart: URL? = if fm.fileExists(atPath: publicPartPrimary.path) {
            publicPartPrimary
        } else if fm.fileExists(atPath: publicPartAlt.path) {
            publicPartAlt
        } else {
            nil
        }

        // Reject mixed/ambiguous partial state when both aria2 state and .downdone-part coexist.
        if aria2Exists && chosenPublicPart != nil {
            return LocalPartialInspection(
                partialURL: dest,
                sidecarURL: httpSidecar,
                aria2StateURL: aria2State,
                format: .aria2Control,
                confirmedPrefixLength: 0,
                prefixSHA256: nil,
                sidecarIdentityMatches: false,
                sidecarETag: nil,
                sidecarLastModified: nil,
                incompatibleReason: L10n.t("Found conflicting partial files from multiple engines; restart cleanly.")
            )
        }

        // Case 1: aria2 control state present
        if aria2Exists {
            guard destExists else {
                return LocalPartialInspection(
                    partialURL: nil,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Found orphaned .aria2 control state without local partial data.")
                )
            }

            let controlData = try? Data(contentsOf: aria2State)
            guard let controlData, let summary = Aria2ControlStateSummary.parse(data: controlData) else {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Unsupported or corrupted .aria2 control file.")
                )
            }

            if summary.hasSparseHoles {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Segmented partial download has non-contiguous pieces and cannot be verified sequentially.")
                )
            }

            if summary.numInFlightPieces > 0 {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Incomplete in-flight pieces remain in .aria2 state; restart with a clean staging file.")
                )
            }

            if let expectedSize = job.expectedSize, expectedSize > 0,
               Int64(summary.totalLength) != expectedSize {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Local .aria2 total size does not match the job.")
                )
            }

            let actualSize = Self.fileSize(at: dest) ?? 0
            guard actualSize >= summary.contiguousByteLength else {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Local partial file is shorter than recorded .aria2 contiguous prefix.")
                )
            }

            // Check http identity sidecar if present
            var identityMatches = true
            var sidecarETag: String?
            var sidecarLastModified: String?
            if fm.fileExists(atPath: httpSidecar.path),
               let raw = try? Data(contentsOf: httpSidecar),
               let decoded = try? JSONDecoder().decode(SidecarIdentityOnly.self, from: raw) {
                let expectedIdentity = Self.aria2PartialIdentity(for: job)
                identityMatches = (decoded.identity == expectedIdentity)
                sidecarETag = decoded.strongETag ?? decoded.etag
                sidecarLastModified = decoded.lastModified
                if !identityMatches {
                    return LocalPartialInspection(
                        partialURL: dest,
                        sidecarURL: httpSidecar,
                        aria2StateURL: aria2State,
                        format: .aria2Control,
                        confirmedPrefixLength: 0,
                        prefixSHA256: nil,
                        sidecarIdentityMatches: false,
                        sidecarETag: nil,
                        sidecarLastModified: nil,
                        incompatibleReason: L10n.t("Local partial sidecar belongs to a different download identity.")
                    )
                }
            }

            let confirmed = min(summary.contiguousByteLength, actualSize)
            if confirmed == 0 && actualSize > 0 {
                return LocalPartialInspection(
                    partialURL: dest,
                    sidecarURL: httpSidecar,
                    aria2StateURL: aria2State,
                    format: .aria2Control,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: identityMatches,
                    sidecarETag: sidecarETag,
                    sidecarLastModified: sidecarLastModified,
                    incompatibleReason: L10n.t("Local .aria2 partial file has no completed contiguous piece.")
                )
            }

            let sha = (computePrefixHash && confirmed > 0)
                ? try DownloadLinkReplacementVerifier.streamingSHA256(at: dest, byteCount: confirmed)
                : nil

            return LocalPartialInspection(
                partialURL: dest,
                sidecarURL: fm.fileExists(atPath: httpSidecar.path) ? httpSidecar : nil,
                aria2StateURL: aria2State,
                format: .aria2Control,
                confirmedPrefixLength: confirmed,
                prefixSHA256: sha,
                sidecarIdentityMatches: identityMatches,
                sidecarETag: sidecarETag,
                sidecarLastModified: sidecarLastModified,
                incompatibleReason: nil
            )
        }

        // Case 2: Public HTTP contiguous partial file (.downdone-part / .downdone.part)
        if let partURL = chosenPublicPart {
            let sidecarURL = partURL.appendingPathExtension("json")
            let actualSize = Self.fileSize(at: partURL) ?? 0
            if actualSize > 0 && !fm.fileExists(atPath: sidecarURL.path) {
                return LocalPartialInspection(
                    partialURL: partURL,
                    sidecarURL: sidecarURL,
                    aria2StateURL: nil,
                    format: .contiguousPart,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: nil,
                    sidecarLastModified: nil,
                    incompatibleReason: L10n.t("Partial file sidecar metadata is missing; cannot verify origin.")
                )
            }

            var etag: String?
            var lastModified: String?
            if fm.fileExists(atPath: sidecarURL.path),
               let raw = try? Data(contentsOf: sidecarURL),
               let sidecar = try? JSONDecoder().decode(SidecarFull.self, from: raw) {
                etag = sidecar.etag
                lastModified = sidecar.lastModified
            }

            if let expectedSize = job.expectedSize, expectedSize >= 0, actualSize > expectedSize {
                return LocalPartialInspection(
                    partialURL: partURL,
                    sidecarURL: sidecarURL,
                    aria2StateURL: nil,
                    format: .contiguousPart,
                    confirmedPrefixLength: 0,
                    prefixSHA256: nil,
                    sidecarIdentityMatches: false,
                    sidecarETag: etag,
                    sidecarLastModified: lastModified,
                    incompatibleReason: L10n.t("Local partial file exceeds expected download size.")
                )
            }

            let sha = (computePrefixHash && actualSize > 0)
                ? try DownloadLinkReplacementVerifier.streamingSHA256(at: partURL, byteCount: actualSize)
                : nil

            return LocalPartialInspection(
                partialURL: partURL,
                sidecarURL: fm.fileExists(atPath: sidecarURL.path) ? sidecarURL : nil,
                aria2StateURL: nil,
                format: .contiguousPart,
                confirmedPrefixLength: actualSize,
                prefixSHA256: sha,
                sidecarIdentityMatches: true,
                sidecarETag: etag,
                sidecarLastModified: lastModified,
                incompatibleReason: nil
            )
        }

        // Case 3: No partial state on disk
        return LocalPartialInspection(
            partialURL: nil,
            sidecarURL: nil,
            aria2StateURL: nil,
            format: .none,
            confirmedPrefixLength: 0,
            prefixSHA256: nil,
            sidecarIdentityMatches: true,
            sidecarETag: nil,
            sidecarLastModified: nil,
            incompatibleReason: nil
        )
    }

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func aria2PartialIdentity(for job: DownloadJob) -> String {
        let size = job.expectedSize.map(String.init) ?? "unknown"
        let digest = SHA256.hash(data: Data("\(job.sourcePath)|\(size)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private struct SidecarIdentityOnly: Decodable {
        let identity: String
        let etag: String?
        let strongETag: String?
        let lastModified: String?
    }

    private struct SidecarFull: Decodable {
        let identity: String
        let etag: String?
        let lastModified: String?
    }
}

/// Low-level result of a single ranged HTTP GET probe or streaming prefix fetch.
struct HTTPRangeProbeResponse: Sendable, Equatable {
    let statusCode: Int
    let finalURL: URL
    let contentType: String?
    let contentDispositionAttachment: Bool
    let contentEncoding: String?
    let contentRangeStart: Int64?
    let contentRangeEnd: Int64?
    let contentRangeTotal: Int64?
    let contentLength: Int64?
    let rawETag: String?
    let lastModified: String?
    let wireBytesReceived: Int64
    let sha256Digest: String?
    let htmlSniffed: Bool
    let bodyTooShortOrLong: Bool
}

enum StrictResumeValidationError: LocalizedError, Sendable, Equatable {
    case unexpectedHTTP200OnResume
    case invalidContentRange(String)
    case unsupportedContentEncoding(String)
    case validatorChangedBetweenVerifyAndResume(expected: String, actual: String?)
    case truncatedOrOversizedBody
    case rangeNotSatisfiable
    case htmlResponse(Int)
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .unexpectedHTTP200OnResume:
            L10n.t("The server returned HTTP 200 instead of 206 Partial Content; resuming in place was aborted to prevent corrupting local data.")
        case .invalidContentRange(let details):
            L10n.f("Invalid HTTP Content-Range response: %@", details)
        case .unsupportedContentEncoding(let enc):
            L10n.f("Server returned compressed Content-Encoding (%@), which is incompatible with byte-range resume.", enc)
        case .validatorChangedBetweenVerifyAndResume:
            L10n.t("The remote file version changed between verification and resume.")
        case .truncatedOrOversizedBody:
            L10n.t("The remote server returned fewer or more bytes than declared.")
        case .rangeNotSatisfiable:
            L10n.t("The server rejected the byte range (HTTP 416).")
        case .htmlResponse:
            L10n.t("The server returned an HTML web page instead of the file.")
        case .httpStatus(let code):
            L10n.f("Unexpected HTTP status %lld.", Int64(code))
        }
    }
}

enum LinkReplacementVerificationOutcome: Sendable, Equatable {
    case verifiedDirectResume(
        evidence: DownloadIdentityEvidence,
        resolvedURL: URL,
        resumeOffset: Int64,
        verificationWireBytes: Int64,
        ifRangeValidator: String?
    )
    case requiresPrefixVerification(
        prefixLength: Int64,
        candidateEvidence: DownloadIdentityEvidence,
        resolvedURL: URL,
        verificationWireBytes: Int64
    )
    case mismatch(String)
    case rangeUnsupported(String)
    case incompatiblePartialState(String)
    case browserRequired(reason: CloudBrowserRequiredReason, pageURL: URL?, message: String)
    case policyBlocked(String)
    case networkUnavailable(String)
}

/// Verifies file identity and HTTP range/version compatibility before replacing a broken link on a paused/failed job.
final class DownloadLinkReplacementVerifier: @unchecked Sendable {
    typealias LinkResolverFn = @Sendable (URL) async throws -> ResolvedLink
    typealias RangeFetchFn = @Sendable (
        _ url: URL,
        _ startOffset: Int64,
        _ endOffsetInclusive: Int64,
        _ ifRangeValidator: String?,
        _ expectedTotalSize: Int64?,
        _ computeSHA256: Bool,
        _ allowLoopbackForTesting: Bool
    ) async throws -> HTTPRangeProbeResponse

    private let resolveLink: LinkResolverFn
    private let fetchRange: RangeFetchFn
    private let allowLoopbackForTesting: Bool

    init(
        allowLoopbackForTesting: Bool = false,
        resolveLink: LinkResolverFn? = nil,
        fetchRange: RangeFetchFn? = nil
    ) {
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.resolveLink = resolveLink ?? { url in
            let resolver = HTTPResolver()
            return try await resolver.resolve(url)
        }
        self.fetchRange = fetchRange ?? { url, start, end, ifRange, expectedTotal, computeSHA256, allowLoopback in
            try await Self.performDefaultRangeFetch(
                url: url,
                startOffset: start,
                endOffsetInclusive: end,
                ifRangeValidator: ifRange,
                expectedTotalSize: expectedTotal,
                computeSHA256: computeSHA256,
                allowLoopbackForTesting: allowLoopback
            )
        }
    }

    /// Evaluates whether `candidateURLString` safely matches `job` and supports strict HTTP resume.
    /// Never mutates persisted job metadata or files on disk.
    func verify(
        job: DownloadJob,
        candidateURLString: String,
        preResolvedLink: ResolvedLink? = nil,
        allowFullPrefixRead: Bool = false
    ) async -> LinkReplacementVerificationOutcome {
        // 1. Validate candidate URL against URL policy
        let trimmed = candidateURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidateURL = URL(string: trimmed) else {
            return .policyBlocked(L10n.t("Enter a valid http(s) URL."))
        }
        do {
            try validateCandidateURL(candidateURL)
        } catch {
            let disposition = CloudLinkErrorClassifier.classify(error: error, url: candidateURL)
            if !disposition.canOpenInBrowser {
                return .policyBlocked(disposition.userMessage)
            }
            return .policyBlocked(error.localizedDescription)
        }

        // 2. Inspect local partial state without mutating anything
        let inspection: LocalPartialInspection
        do {
            inspection = try LocalPartialInspection.inspect(job: job, computePrefixHash: true)
        } catch {
            return .incompatiblePartialState(error.localizedDescription)
        }

        if let incompatible = inspection.incompatibleReason {
            return .incompatiblePartialState(incompatible)
        }

        var oldEvidence = DownloadIdentityEvidence.fromMetadata(job.metadata, job: job)
        if inspection.confirmedPrefixLength > 0 {
            oldEvidence.localPrefixLength = inspection.confirmedPrefixLength
            oldEvidence.localPrefixSHA256 = inspection.prefixSHA256
            oldEvidence.partialFormat = inspection.format
            if oldEvidence.strongETag == nil {
                oldEvidence.strongETag = DownloadIdentityEvidence.strongETag(from: inspection.sidecarETag)
            }
            if oldEvidence.lastModified == nil {
                oldEvidence.lastModified = inspection.sidecarLastModified
            }
        }

        // 3. Resolve candidate URL (or use pre-resolved link from browser/provider)
        let resolved: ResolvedLink
        if let preResolvedLink {
            resolved = preResolvedLink
        } else {
            do {
                resolved = try await resolveLink(candidateURL)
            } catch {
                let disposition = CloudLinkErrorClassifier.classify(error: error, url: candidateURL)
                switch disposition {
                case .browserRequired(let reason, let pageURL, let message):
                    return .browserRequired(reason: reason, pageURL: pageURL, message: message)
                case .policyBlocked:
                    return .policyBlocked(disposition.userMessage)
                case .networkUnavailable:
                    return .networkUnavailable(disposition.userMessage)
                default:
                    return .networkUnavailable(error.localizedDescription)
                }
            }
        }

        if resolved.resourceType == .webPage {
            let disposition = CloudLinkErrorClassifier.classify(resolved: resolved)
            switch disposition {
            case .browserRequired(let reason, let pageURL, let message):
                return .browserRequired(reason: reason, pageURL: pageURL, message: message)
            default:
                return .browserRequired(
                    reason: .webPage,
                    pageURL: resolved.originalURL,
                    message: disposition.userMessage
                )
            }
        }

        let targetFetchURLString = resolved.payload["directURL"] ?? resolved.normalizedURL.absoluteString
        guard let targetFetchURL = URL(string: targetFetchURLString) else {
            return .policyBlocked(L10n.t("Resolved download URL is invalid."))
        }
        do {
            try validateCandidateURL(targetFetchURL)
        } catch {
            return .policyBlocked(error.localizedDescription)
        }

        // 4. Probe byte 0-0 with Accept-Encoding: identity and strict 206 validation
        var totalWireBytes: Int64 = 0
        let probe: HTTPRangeProbeResponse
        do {
            probe = try await fetchRange(
                targetFetchURL,
                0,
                0,
                nil,
                oldEvidence.expectedTotalSize,
                false,
                allowLoopbackForTesting
            )
            totalWireBytes += probe.wireBytesReceived
        } catch {
            let disposition = CloudLinkErrorClassifier.classify(error: error, url: candidateURL)
            if case .browserRequired(let reason, let pageURL, let message) = disposition {
                return .browserRequired(reason: reason, pageURL: pageURL, message: message)
            }
            return .networkUnavailable(error.localizedDescription)
        }

        // Reject compressed responses
        if let encError = Self.validateContentEncoding(probe.contentEncoding) {
            return .rangeUnsupported(encError.localizedDescription)
        }

        // Handle HTML page disguise
        if (200...299).contains(probe.statusCode),
           (probe.htmlSniffed || CloudLinkErrorClassifier.isHTMLContentType(probe.contentType)),
           !probe.contentDispositionAttachment,
           !CloudLinkErrorClassifier.isHTMLExpectedFile(fileName: job.name) {
            return .browserRequired(
                reason: .htmlInsteadOfFile,
                pageURL: candidateURL,
                message: CloudLinkErrorClassifier.defaultBrowserGuidance
            )
        }

        if [401, 403, 410].contains(probe.statusCode) {
            return .browserRequired(
                reason: .authorizationRequired,
                pageURL: candidateURL,
                message: CloudLinkErrorClassifier.defaultBrowserGuidance
            )
        }

        if probe.statusCode == 200 {
            if inspection.confirmedPrefixLength > 0 {
                return .rangeUnsupported(StrictResumeValidationError.unexpectedHTTP200OnResume.localizedDescription)
            }
            // Fresh 0-byte download can start from scratch cleanly if server only sends 200, unless metadata contradicts.
            let freshTotal = probe.contentLength ?? resolved.size
            if let oldTotal = oldEvidence.expectedTotalSize, let freshTotal, oldTotal != freshTotal {
                return .mismatch(L10n.f(
                    "Remote file size (%lld) does not match recorded size (%lld).",
                    freshTotal,
                    oldTotal
                ))
            }
            let newEvidence = buildCandidateEvidence(
                job: job,
                candidateURL: candidateURL,
                resolved: resolved,
                probe: probe,
                resolvedTotal: freshTotal,
                prefixLength: 0,
                prefixSHA256: nil
            )
            return .verifiedDirectResume(
                evidence: newEvidence,
                resolvedURL: targetFetchURL,
                resumeOffset: 0,
                verificationWireBytes: totalWireBytes,
                ifRangeValidator: newEvidence.ifRangeValidator
            )
        }

        guard probe.statusCode == 206 else {
            if probe.statusCode == 416 {
                return .rangeUnsupported(StrictResumeValidationError.rangeNotSatisfiable.localizedDescription)
            }
            return .networkUnavailable(StrictResumeValidationError.httpStatus(probe.statusCode).localizedDescription)
        }

        // Strict Content-Range check on probe (bytes 0-0/<total>)
        guard let start = probe.contentRangeStart,
              let end = probe.contentRangeEnd,
              start == 0,
              end >= start else {
            return .rangeUnsupported(StrictResumeValidationError.invalidContentRange("Expected bytes 0-0/*").localizedDescription)
        }

        guard let remoteTotal = probe.contentRangeTotal ?? resolved.size else {
            return .rangeUnsupported(L10n.t("The remote server did not report an exact total size in Content-Range."))
        }

        if let oldTotal = oldEvidence.expectedTotalSize, oldTotal != remoteTotal {
            return .mismatch(L10n.f(
                "Remote file size (%lld bytes) differs from recorded size (%lld bytes).",
                remoteTotal,
                oldTotal
            ))
        }

        if inspection.confirmedPrefixLength > remoteTotal {
            return .mismatch(L10n.f(
                "Local partial prefix (%lld bytes) is larger than remote file (%lld bytes).",
                inspection.confirmedPrefixLength,
                remoteTotal
            ))
        }

        let newStrongETag = DownloadIdentityEvidence.strongETag(from: probe.rawETag)
        let newContentSHA256 = DownloadIdentityEvidence.normalizedSHA256(
            resolved.payload["sha256"] ?? resolved.metadata["sha256"]
        )
        let newProviderObjectID = DownloadIdentityEvidence.cleanedNonEmpty(
            resolved.payload["providerObjectID"] ?? resolved.metadata["providerObjectID"]
        )
        let newProviderRevision = DownloadIdentityEvidence.cleanedNonEmpty(
            resolved.payload["providerRevision"] ?? resolved.metadata["providerRevision"]
        )
        let newHost = (probe.finalURL.host ?? targetFetchURL.host)?.lowercased()
        let newCanonical = DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)

        var candidateEvidence = buildCandidateEvidence(
            job: job,
            candidateURL: candidateURL,
            resolved: resolved,
            probe: probe,
            resolvedTotal: remoteTotal,
            prefixLength: inspection.confirmedPrefixLength,
            prefixSHA256: inspection.prefixSHA256
        )

        // 5. Hard contradictions reject immediately even at 0 local bytes
        if let oldObj = oldEvidence.providerObjectID,
           let newObj = newProviderObjectID,
           oldObj != newObj {
            return .mismatch(L10n.t("The replacement link points to a different cloud item."))
        }
        if let oldRev = oldEvidence.providerRevision,
           let newRev = newProviderRevision,
           oldRev != newRev {
            return .mismatch(L10n.t("The cloud file revision changed since the download started."))
        }
        if let oldSHA = oldEvidence.contentSHA256,
           let newSHA = newContentSHA256,
           oldSHA != newSHA {
            return .mismatch(L10n.t("Remote SHA-256 hash does not match the recorded file."))
        }
        if let oldHost = oldEvidence.originHost,
           let newHost,
           oldHost == newHost,
           let oldCanon = oldEvidence.canonicalURL,
           oldCanon == newCanonical,
           let oldETag = oldEvidence.strongETag,
           let newETag = newStrongETag,
           oldETag != newETag {
            return .mismatch(L10n.t("The server ETag changed on the same origin; the file may have been replaced."))
        }

        // If 0 partial bytes exist, we can safely start from offset 0
        if inspection.confirmedPrefixLength == 0 {
            return .verifiedDirectResume(
                evidence: candidateEvidence,
                resolvedURL: targetFetchURL,
                resumeOffset: 0,
                verificationWireBytes: totalWireBytes,
                ifRangeValidator: candidateEvidence.ifRangeValidator
            )
        }

        // 6. Strong Proof Tier 1 (avoids re-reading prefix over network)
        // 6A. Authoritative full-file SHA-256 match
        if let oldSHA = oldEvidence.contentSHA256,
           let newSHA = newContentSHA256,
           oldSHA == newSHA {
            return .verifiedDirectResume(
                evidence: candidateEvidence,
                resolvedURL: targetFetchURL,
                resumeOffset: inspection.confirmedPrefixLength,
                verificationWireBytes: totalWireBytes,
                ifRangeValidator: candidateEvidence.ifRangeValidator
            )
        }

        // 6B. Authoritative provider objectID + revision match (non-generic HTTP)
        if let oldProv = oldEvidence.providerID,
           oldProv == resolved.providerID,
           oldProv != .http,
           oldProv != .browser,
           let oldObj = oldEvidence.providerObjectID,
           let newObj = newProviderObjectID,
           oldObj == newObj,
           let oldRev = oldEvidence.providerRevision,
           let newRev = newProviderRevision,
           oldRev == newRev {
            return .verifiedDirectResume(
                evidence: candidateEvidence,
                resolvedURL: targetFetchURL,
                resumeOffset: inspection.confirmedPrefixLength,
                verificationWireBytes: totalWireBytes,
                ifRangeValidator: candidateEvidence.ifRangeValidator
            )
        }

        // 6C. Same-origin strong ETag match (NEVER cross-origin!)
        if let oldHost = oldEvidence.originHost,
           let newHost,
           oldHost == newHost,
           let oldCanon = oldEvidence.canonicalURL,
           oldCanon == newCanonical,
           let oldETag = oldEvidence.strongETag,
           let newETag = newStrongETag,
           oldETag == newETag {
            return .verifiedDirectResume(
                evidence: candidateEvidence,
                resolvedURL: targetFetchURL,
                resumeOffset: inspection.confirmedPrefixLength,
                verificationWireBytes: totalWireBytes,
                ifRangeValidator: candidateEvidence.ifRangeValidator
            )
        }

        // 7. Tier 2: Full-prefix cryptographic comparison while pinning server version
        guard let pinnedValidator = candidateEvidence.ifRangeValidator else {
            return .rangeUnsupported(L10n.t("The new link did not provide a strong ETag or Last-Modified validator to lock version during prefix verification."))
        }

        guard let localPrefixSHA = inspection.prefixSHA256 else {
            return .incompatiblePartialState(L10n.t("Could not compute SHA-256 of the local partial prefix."))
        }

        if !allowFullPrefixRead {
            return .requiresPrefixVerification(
                prefixLength: inspection.confirmedPrefixLength,
                candidateEvidence: candidateEvidence,
                resolvedURL: targetFetchURL,
                verificationWireBytes: totalWireBytes
            )
        }

        let prefixFetch: HTTPRangeProbeResponse
        do {
            prefixFetch = try await fetchRange(
                targetFetchURL,
                0,
                inspection.confirmedPrefixLength - 1,
                pinnedValidator,
                remoteTotal,
                true,
                allowLoopbackForTesting
            )
            totalWireBytes += prefixFetch.wireBytesReceived
        } catch {
            return .networkUnavailable(error.localizedDescription)
        }

        if let encError = Self.validateContentEncoding(prefixFetch.contentEncoding) {
            return .rangeUnsupported(encError.localizedDescription)
        }

        guard prefixFetch.statusCode == 206 else {
            if prefixFetch.statusCode == 200 {
                return .rangeUnsupported(StrictResumeValidationError.unexpectedHTTP200OnResume.localizedDescription)
            }
            if prefixFetch.statusCode == 416 {
                return .rangeUnsupported(StrictResumeValidationError.rangeNotSatisfiable.localizedDescription)
            }
            return .networkUnavailable(StrictResumeValidationError.httpStatus(prefixFetch.statusCode).localizedDescription)
        }

        guard !prefixFetch.bodyTooShortOrLong,
              prefixFetch.contentRangeStart == 0,
              prefixFetch.contentRangeEnd == inspection.confirmedPrefixLength - 1,
              prefixFetch.contentRangeTotal == remoteTotal else {
            return .rangeUnsupported(StrictResumeValidationError.truncatedOrOversizedBody.localizedDescription)
        }

        // Detect version drift during the prefix verification fetch itself
        let prefixValidator = DownloadIdentityEvidence.strongETag(from: prefixFetch.rawETag)
            ?? DownloadIdentityEvidence.cleanedNonEmpty(prefixFetch.lastModified)
        if let prefixValidator, prefixValidator != pinnedValidator {
            return .mismatch(StrictResumeValidationError.validatorChangedBetweenVerifyAndResume(
                expected: pinnedValidator,
                actual: prefixValidator
            ).localizedDescription)
        }

        guard let remotePrefixSHA = prefixFetch.sha256Digest,
              remotePrefixSHA == localPrefixSHA else {
            return .mismatch(L10n.t("The remote prefix bytes do not match the saved local partial file."))
        }

        candidateEvidence.localPrefixLength = inspection.confirmedPrefixLength
        candidateEvidence.localPrefixSHA256 = localPrefixSHA

        return .verifiedDirectResume(
            evidence: candidateEvidence,
            resolvedURL: targetFetchURL,
            resumeOffset: inspection.confirmedPrefixLength,
            verificationWireBytes: totalWireBytes,
            ifRangeValidator: pinnedValidator
        )
    }

    // MARK: - Strict HTTP Resume Validation Helpers

    static func validateContentEncoding(_ raw: String?) -> StrictResumeValidationError? {
        guard let trimmed = DownloadIdentityEvidence.cleanedNonEmpty(raw) else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower == "identity" {
            return nil
        }
        return .unsupportedContentEncoding(trimmed)
    }

    /// Validates an HTTP response before appending resumed bytes to a verified partial prefix.
    /// Ensures 206-only semantics when `strict206Only` is set, exact Content-Range bounds,
    /// `identity` Content-Encoding, and unchanged version validator between verify & resume.
    static func validateResumeHTTPResponse(
        statusCode: Int,
        currentOffset: Int64,
        contentRangeHeader: String?,
        contentLength: Int64?,
        contentEncoding: String?,
        responseRawETag: String?,
        responseLastModified: String?,
        pinnedValidator: String?,
        expectedTotal: Int64?,
        strict206Only: Bool
    ) throws -> Int64? {
        if let encError = validateContentEncoding(contentEncoding) {
            throw encError
        }

        if statusCode == 416 {
            throw StrictResumeValidationError.rangeNotSatisfiable
        }

        if statusCode == 200 {
            if strict206Only && currentOffset > 0 {
                throw StrictResumeValidationError.unexpectedHTTP200OnResume
            }
            return contentLength
        }

        guard statusCode == 206 else {
            throw StrictResumeValidationError.httpStatus(statusCode)
        }

        guard let contentRangeHeader,
              let parsed = parseStrictContentRange(contentRangeHeader),
              parsed.start == currentOffset else {
            throw StrictResumeValidationError.invalidContentRange(contentRangeHeader ?? "<missing>")
        }

        if let pinnedValidator = DownloadIdentityEvidence.cleanedNonEmpty(pinnedValidator) {
            let candidateValidator = DownloadIdentityEvidence.strongETag(from: responseRawETag)
                ?? DownloadIdentityEvidence.cleanedNonEmpty(responseLastModified)
            if let candidateValidator, candidateValidator != pinnedValidator {
                throw StrictResumeValidationError.validatorChangedBetweenVerifyAndResume(
                    expected: pinnedValidator,
                    actual: candidateValidator
                )
            }
        }

        let resolvedTotal = parsed.total
            ?? contentLength.map { currentOffset + $0 }
            ?? parsed.end.map { $0 + 1 }

        if let expectedTotal, let resolvedTotal, resolvedTotal != expectedTotal {
            throw StrictResumeValidationError.invalidContentRange(
                "Total \(resolvedTotal) does not match expected \(expectedTotal)"
            )
        }

        if let end = parsed.end, let total = resolvedTotal, end >= total {
            throw StrictResumeValidationError.invalidContentRange(contentRangeHeader)
        }

        return resolvedTotal
    }

    static func parseStrictContentRange(_ value: String) -> (start: Int64, end: Int64?, total: Int64?)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let remainder = trimmed.dropFirst("bytes ".count)
        let slashParts = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }

        let rangePart = slashParts[0].trimmingCharacters(in: .whitespaces)
        let totalPart = slashParts[1].trimmingCharacters(in: .whitespaces)
        guard rangePart != "*" else { return nil }

        let dashParts = rangePart.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0].trimmingCharacters(in: .whitespaces)),
              start >= 0,
              let end = Int64(dashParts[1].trimmingCharacters(in: .whitespaces)),
              end >= start else {
            return nil
        }

        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else {
            guard let parsedTotal = Int64(totalPart), parsedTotal > end else { return nil }
            total = parsedTotal
        }
        return (start: start, end: end, total: total)
    }

    /// Streams `byteCount` bytes from `url` without loading the prefix into memory.
    static func streamingSHA256(at url: URL, byteCount: Int64) throws -> String {
        guard byteCount >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = byteCount
        let chunkCap = 256 * 1024
        while remaining > 0 {
            let toRead = Int(min(Int64(chunkCap), remaining))
            guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            hasher.update(data: chunk)
            remaining -= Int64(chunk.count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private helpers

    private func validateCandidateURL(_ url: URL) throws {
        try HTTPURLPolicy.validate(url, allowLoopbackForTesting: allowLoopbackForTesting)
    }

    private func buildCandidateEvidence(
        job: DownloadJob,
        candidateURL: URL,
        resolved: ResolvedLink,
        probe: HTTPRangeProbeResponse,
        resolvedTotal: Int64?,
        prefixLength: Int64,
        prefixSHA256: String?
    ) -> DownloadIdentityEvidence {
        let host = (probe.finalURL.host ?? candidateURL.host)?.lowercased()
        let canonical = DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)
        let inferredEngine: DownloadEngineKind = {
            if [ProviderID.googleDrive, .dropbox, .oneDrive].contains(resolved.providerID) {
                return .cloudPublic
            }
            if resolved.providerID == .yandexDisk {
                return .publicHTTP
            }
            return job.engineID
        }()
        return DownloadIdentityEvidence(
            providerID: resolved.providerID,
            providerObjectID: DownloadIdentityEvidence.cleanedNonEmpty(
                resolved.payload["providerObjectID"] ?? resolved.metadata["providerObjectID"]
            ),
            providerRevision: DownloadIdentityEvidence.cleanedNonEmpty(
                resolved.payload["providerRevision"] ?? resolved.metadata["providerRevision"]
            ),
            contentSHA256: DownloadIdentityEvidence.normalizedSHA256(
                resolved.payload["sha256"] ?? resolved.metadata["sha256"]
            ),
            originHost: host,
            canonicalURL: canonical,
            strongETag: DownloadIdentityEvidence.strongETag(from: probe.rawETag),
            lastModified: DownloadIdentityEvidence.cleanedNonEmpty(probe.lastModified),
            expectedTotalSize: resolvedTotal ?? job.expectedSize,
            engineKind: inferredEngine,
            partialFormat: prefixLength > 0 ? .contiguousPart : .none,
            localPrefixLength: prefixLength,
            localPrefixSHA256: prefixSHA256
        )
    }

    private static func performDefaultRangeFetch(
        url: URL,
        startOffset: Int64,
        endOffsetInclusive: Int64,
        ifRangeValidator: String?,
        expectedTotalSize: Int64?,
        computeSHA256: Bool,
        allowLoopbackForTesting: Bool
    ) async throws -> HTTPRangeProbeResponse {
        let delegate = StreamingRangeFetchDelegate(
            expectedLength: max(0, endOffsetInclusive - startOffset + 1),
            computeSHA256: computeSHA256,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("DownDone/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(startOffset)-\(endOffsetInclusive)", forHTTPHeaderField: "Range")
        if let ifRangeValidator, !ifRangeValidator.isEmpty {
            request.setValue(ifRangeValidator, forHTTPHeaderField: "If-Range")
        }

        return try await delegate.run(session: session, request: request, fallbackTotal: expectedTotalSize)
    }
}

private final class StreamingRangeFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let expectedLength: Int64
    private let computeSHA256: Bool
    private let allowLoopbackForTesting: Bool

    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPRangeProbeResponse, Error>?
    private var task: URLSessionDataTask?
    private var responseInfo: HTTPURLResponse?
    private var hasher = SHA256()
    private var bytesReceived: Int64 = 0
    private var htmlSniffed = false
    private var checkedPrefixSniff = false
    private var bodyTooShortOrLong = false
    private var finished = false
    private var redirectCount = 0
    private var redirectFailure: Error?

    init(expectedLength: Int64, computeSHA256: Bool, allowLoopbackForTesting: Bool) {
        self.expectedLength = expectedLength
        self.computeSHA256 = computeSHA256
        self.allowLoopbackForTesting = allowLoopbackForTesting
        super.init()
    }

    func run(
        session: URLSession,
        request: URLRequest,
        fallbackTotal: Int64?
    ) async throws -> HTTPRangeProbeResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                self.continuation = cont
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let t = self.task
            lock.unlock()
            t?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, redirectCount < 5 else {
            redirectFailure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(nil)
            return
        }
        do {
            try HTTPURLPolicy.validate(target, allowLoopbackForTesting: allowLoopbackForTesting)
            redirectCount += 1
            var sanitized = request
            if let orig = task.originalRequest?.url,
               orig.host?.lowercased() != target.host?.lowercased()
                || orig.scheme?.lowercased() != target.scheme?.lowercased()
                || orig.port != target.port {
                sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(sanitized)
        } catch {
            redirectFailure = error
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.responseInfo = http
        lock.unlock()

        // If server ignored Range (200) or returned HTML content-type when we asked for a range,
        // inspect at most initial bytes or cancel immediately without pulling full payload.
        if http.statusCode != 206 {
            if !computeSHA256 {
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if !checkedPrefixSniff && !data.isEmpty {
            checkedPrefixSniff = true
            htmlSniffed = CloudLinkErrorClassifier.looksLikeHTMLPayload(data)
        }
        let nextCount = bytesReceived + Int64(data.count)
        let cap = expectedLength > 0 ? expectedLength + 64 : 65536
        if nextCount > cap {
            bytesReceived = nextCount
            bodyTooShortOrLong = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        bytesReceived = nextCount
        if computeSHA256 {
            hasher.update(data: data)
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = self.continuation
        self.continuation = nil
        let http = self.responseInfo
        let redirErr = self.redirectFailure
        let count = self.bytesReceived
        let tooLong = self.bodyTooShortOrLong
        let sniffed = self.htmlSniffed
        let digest = computeSHA256 ? hasher.finalize().map { String(format: "%02x", $0) }.joined() : nil
        lock.unlock()

        guard let cont else { return }
        if let redirErr {
            cont.resume(throwing: redirErr)
            return
        }
        guard let http else {
            cont.resume(throwing: error ?? HTTPRangeDownloadError.invalidResponse)
            return
        }

        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        let parsedRange = contentRange.flatMap(DownloadLinkReplacementVerifier.parseStrictContentRange)
        let contentLen = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let disposition = ContentDisposition.parse(http.value(forHTTPHeaderField: "Content-Disposition"))
        let contentEncoding = http.value(forHTTPHeaderField: "Content-Encoding")
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        let is206ShortOrLong = (http.statusCode == 206) && (tooLong || (expectedLength > 0 && count != expectedLength))

        // If task was cancelled deliberately after header inspection (e.g. non-206 or oversized abort), return response metadata
        let isCancelError = (error as? URLError)?.code == .cancelled
        if let error, !isCancelError, http.statusCode == 206, !tooLong {
            cont.resume(throwing: error)
            return
        }

        cont.resume(returning: HTTPRangeProbeResponse(
            statusCode: http.statusCode,
            finalURL: http.url ?? task.originalRequest?.url ?? URL(string: "https://invalid.test")!,
            contentType: contentType,
            contentDispositionAttachment: disposition?.isAttachment == true,
            contentEncoding: contentEncoding,
            contentRangeStart: parsedRange?.start,
            contentRangeEnd: parsedRange?.end,
            contentRangeTotal: parsedRange?.total,
            contentLength: contentLen,
            rawETag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            wireBytesReceived: count,
            sha256Digest: digest,
            htmlSniffed: sniffed,
            bodyTooShortOrLong: is206ShortOrLong
        ))
    }
}
