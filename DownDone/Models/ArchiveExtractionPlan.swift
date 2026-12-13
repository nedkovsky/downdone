import Foundation

/// Secret-free persisted representation of an archive location.
/// Never stores OAuth access tokens, refresh tokens, headers, or temporary pre-signed URLs.
enum PersistedArchiveTargetDescriptor: Codable, Sendable, Equatable {
    case cloud(
        accountID: String,
        providerID: ProviderID,
        remoteName: String,
        path: String,
        itemID: String?,
        knownSize: Int64?,
        knownModified: Date?
    )
    case iCloud(
        accountID: String,
        rootPath: String,
        relativePath: String,
        knownSize: Int64?,
        knownModified: Date?
    )
    case local(
        path: String,
        accountID: String,
        knownSize: Int64?,
        knownModified: Date?
    )
    case http(
        urlString: String,
        accountID: String,
        allowLoopbackForTesting: Bool
    )

    init(sanitizedFrom target: RemoteFileTarget) throws {
        switch target {
        case .cloud(let accountID, let providerID, let remoteName, let path, let itemID, let size, let modified):
            self = .cloud(
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                itemID: itemID,
                knownSize: size,
                knownModified: modified
            )
        case .iCloud(let accountID, let rootURL, let relativePath, let size, let modified):
            self = .iCloud(
                accountID: accountID,
                rootPath: rootURL.path,
                relativePath: relativePath,
                knownSize: size,
                knownModified: modified
            )
        case .local(let url, let accountID, let size, let modified):
            self = .local(
                path: url.path,
                accountID: accountID,
                knownSize: size,
                knownModified: modified
            )
        case .http(let url, let accountID, let headers, let allowLoopbackForTesting):
            guard headers.isEmpty else {
                throw ArchiveError.unsupportedSource(
                    size: nil,
                    reason: L10n.t("Temporary authenticated HTTP links cannot be persisted for background extraction.")
                )
            }
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw ArchiveError.corruptedArchive("Invalid HTTP archive URL.")
            }
            if let queryItems = components.queryItems, !queryItems.isEmpty {
                let forbiddenQueryKeys: Set<String> = [
                    "token", "access_token", "auth", "signature", "sig",
                    "x-amz-signature", "x-amz-credential", "x-goog-signature",
                    "temp_url_sig", "expires", "hdnts"
                ]
                if queryItems.contains(where: { forbiddenQueryKeys.contains($0.name.lowercased()) }) {
                    throw ArchiveError.unsupportedSource(
                        size: nil,
                        reason: L10n.t("Temporary pre-signed URLs cannot be persisted for background extraction.")
                    )
                }
            }
            self = .http(
                urlString: components.string ?? url.absoluteString,
                accountID: accountID,
                allowLoopbackForTesting: allowLoopbackForTesting
            )
        }
    }

    func toRemoteTarget() throws -> RemoteFileTarget {
        switch self {
        case .cloud(let accountID, let providerID, let remoteName, let path, let itemID, let knownSize, let knownModified):
            return .cloud(
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                itemID: itemID,
                knownSize: knownSize,
                knownModified: knownModified
            )
        case .iCloud(let accountID, let rootPath, let relativePath, let knownSize, let knownModified):
            return .iCloud(
                accountID: accountID,
                rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
                relativePath: relativePath,
                knownSize: knownSize,
                knownModified: knownModified
            )
        case .local(let path, let accountID, let knownSize, let knownModified):
            return .local(
                url: URL(fileURLWithPath: path),
                accountID: accountID,
                knownSize: knownSize,
                knownModified: knownModified
            )
        case .http(let urlString, let accountID, let allowLoopbackForTesting):
            guard let url = URL(string: urlString) else {
                throw ArchiveError.corruptedArchive("Invalid persisted HTTP archive URL.")
            }
            return .http(
                url: url,
                accountID: accountID,
                headers: [:],
                allowLoopbackForTesting: allowLoopbackForTesting
            )
        }
    }
}

/// Persisted selective extraction job plan stored outside `history.json` under `0600` permissions.
struct ArchiveExtractionPlan: Codable, Sendable, Equatable {
    let jobID: UUID
    let archiveName: String
    let archiveParentPath: String
    let targetDescriptor: PersistedArchiveTargetDescriptor
    let versionToken: RemoteVersionToken
    let fileSize: UInt64
    let encoding: ArchiveFilenameEncoding
    let comment: String
    let centralDirectoryOffset: UInt64
    let centralDirectorySize: UInt64
    let isZip64: Bool
    let entries: [ArchiveEntry]
    let totalCompressedBytes: UInt64
    let totalUncompressedBytes: UInt64
    let allowOverwrite: Bool

    var fileEntries: [ArchiveEntry] {
        entries.filter { !$0.isDirectory }
    }

    var archiveIndex: ArchiveIndex {
        ArchiveIndex(
            format: .zip,
            archiveName: archiveName,
            fileSize: fileSize,
            isZip64: isZip64,
            versionToken: versionToken,
            encoding: encoding,
            comment: comment,
            centralDirectoryOffset: centralDirectoryOffset,
            centralDirectorySize: centralDirectorySize,
            entries: entries
        )
    }

    static func make(
        jobID: UUID = UUID(),
        index: ArchiveIndex,
        entries: [ArchiveEntry],
        target: RemoteFileTarget,
        archiveParentPath: String,
        allowOverwrite: Bool
    ) throws -> ArchiveExtractionPlan {
        let descriptor = try PersistedArchiveTargetDescriptor(sanitizedFrom: target)
        let files = entries.filter { !$0.isDirectory }
        let compressed = files.reduce(UInt64(0)) { $0 &+ $1.compressedSize }
        let uncompressed = files.reduce(UInt64(0)) { $0 &+ $1.uncompressedSize }
        return ArchiveExtractionPlan(
            jobID: jobID,
            archiveName: index.archiveName,
            archiveParentPath: archiveParentPath,
            targetDescriptor: descriptor,
            versionToken: index.versionToken,
            fileSize: index.fileSize,
            encoding: index.encoding,
            comment: index.comment,
            centralDirectoryOffset: index.centralDirectoryOffset,
            centralDirectorySize: index.centralDirectorySize,
            isZip64: index.isZip64,
            entries: entries,
            totalCompressedBytes: compressed,
            totalUncompressedBytes: uncompressed,
            allowOverwrite: allowOverwrite
        )
    }
}

/// Private disk store for selective archive extraction plans (`archive-extractions/<jobID>.json`).
final class ArchiveExtractionPlanStore: Sendable {
    static let shared = ArchiveExtractionPlanStore()

    let rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = base
                .appendingPathComponent("DownDone", isDirectory: true)
                .appendingPathComponent("archive-extractions", isDirectory: true)
        }
    }

    private func planURL(for jobID: UUID) -> URL {
        rootURL.appendingPathComponent("\(jobID.uuidString).json", isDirectory: false)
    }

    func save(_ plan: ArchiveExtractionPlan) throws {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(plan)
        let url = planURL(for: plan.jobID)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func load(jobID: UUID) -> ArchiveExtractionPlan? {
        let url = planURL(for: jobID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ArchiveExtractionPlan.self, from: data)
    }

    func hasPlan(jobID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: planURL(for: jobID).path)
    }

    func remove(jobID: UUID) {
        try? FileManager.default.removeItem(at: planURL(for: jobID))
    }
}
