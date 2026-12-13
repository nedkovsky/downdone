import Foundation

struct ArchiveOpenResult: Sendable {
    let index: ArchiveIndex
    let metrics: TransferMetrics
    let loadedFromCache: Bool
}

protocol ArchiveReader: Sendable {
    var format: ArchiveFormat { get }

    func openIndex(
        target: RemoteFileTarget,
        archiveName: String,
        encoding: ArchiveFilenameEncoding,
        cache: ArchiveIndexCache?,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> ArchiveOpenResult

    func resolveDataOffset(
        for entry: ArchiveEntry,
        target: RemoteFileTarget,
        expectedVersion: RemoteVersionToken,
        fileSize: UInt64,
        metrics: inout TransferMetrics
    ) async throws -> UInt64
}
