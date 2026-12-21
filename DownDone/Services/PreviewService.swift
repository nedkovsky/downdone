import Combine
import Foundation

struct ArchivePreviewContext: Sendable, Equatable {
    let archiveIndex: ArchiveIndex
    let entry: ArchiveEntry
    let archiveTarget: RemoteFileTarget
}

struct PreviewableItem: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let path: String
    let size: Int64?
    let modified: Date?
    let mimeType: String?
    let format: PreviewFormat
    let target: RemoteFileTarget
    let storageItem: StorageItem?
    let localURL: URL?
    let archiveContext: ArchivePreviewContext?

    init(
        id: String,
        name: String,
        path: String,
        size: Int64?,
        modified: Date?,
        mimeType: String?,
        format: PreviewFormat,
        target: RemoteFileTarget,
        storageItem: StorageItem?,
        localURL: URL?,
        archiveContext: ArchivePreviewContext? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.size = size
        self.modified = modified
        self.mimeType = mimeType
        self.format = format
        self.target = target
        self.storageItem = storageItem
        self.localURL = localURL
        self.archiveContext = archiveContext
    }

    static func fromArchiveEntry(
        _ entry: ArchiveEntry,
        in index: ArchiveIndex,
        target: RemoteFileTarget
    ) -> PreviewableItem? {
        guard !entry.isDirectory,
              let format = PreviewFormat.from(fileName: entry.name) else {
            return nil
        }
        return PreviewableItem(
            id: "archive:\(target.providerKey):\(target.accountKey):\(entry.id)",
            name: entry.name,
            path: entry.path,
            size: Int64(exactly: entry.uncompressedSize),
            modified: entry.modified,
            mimeType: format.mimeType,
            format: format,
            target: target,
            storageItem: nil,
            localURL: nil,
            archiveContext: ArchivePreviewContext(
                archiveIndex: index,
                entry: entry,
                archiveTarget: target
            )
        )
    }

    static func fromStorageItem(_ item: StorageItem, connection: StorageConnection?, account: Account?) -> PreviewableItem? {
        guard !item.isDirectory,
              let format = PreviewFormat.from(fileName: item.name, mimeType: item.mimeType) else {
            return nil
        }
        let target: RemoteFileTarget
        if item.providerID == .iCloudDrive,
           let folderURL = account?.folderURL {
            target = .iCloud(
                accountID: item.accountID,
                rootURL: folderURL,
                relativePath: item.path,
                knownSize: item.size,
                knownModified: item.modified
            )
        } else {
            target = .cloud(
                accountID: item.accountID,
                providerID: item.providerID,
                remoteName: item.remoteName,
                path: item.path,
                itemID: nil,
                knownSize: item.size,
                knownModified: item.modified
            )
        }
        return PreviewableItem(
            id: item.id,
            name: item.name,
            path: item.path,
            size: item.size,
            modified: item.modified,
            mimeType: item.mimeType,
            format: format,
            target: target,
            storageItem: item,
            localURL: nil
        )
    }

    static func fromLocalEntry(_ entry: LocalFileEntry) -> PreviewableItem? {
        guard !entry.isDirectory,
              let format = PreviewFormat.from(fileName: entry.name) else {
            return nil
        }
        return PreviewableItem(
            id: entry.url.path,
            name: entry.name,
            path: entry.url.path,
            size: entry.size,
            modified: nil,
            mimeType: format.mimeType,
            format: format,
            target: .local(url: entry.url, knownSize: entry.size, knownModified: nil),
            storageItem: nil,
            localURL: entry.url
        )
    }
}

struct PreviewLoadedDocument: Sendable, Equatable {
    let item: PreviewableItem
    let format: PreviewFormat
    let data: Data
    let mimeType: String
    let originalWidth: Int?
    let originalHeight: Int?
    let originalSize: Int64?
    let bytesTransferred: Int64
    let sourceTier: PreviewSourceTier
    let pageCount: Int?
}

enum PreviewLoadState: Equatable {
    case idle
    case loading(item: PreviewableItem)
    case needsConfirmation(item: PreviewableItem, size: Int64?, limit: Int64, isEvictedPlaceholder: Bool)
    case loaded(PreviewLoadedDocument)
    case failed(item: PreviewableItem, message: String, isAuthorizationError: Bool)
}

/// Async semaphore enforcing max concurrent preview network/rclone operations
/// with full cooperative Task cancellation support.
actor PreviewConcurrencyLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if active < limit {
            active += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.continuation.resume()
        } else {
            active = max(0, active - 1)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        removed.continuation.resume(throwing: CancellationError())
    }
}

@MainActor
final class PreviewService: ObservableObject {
    nonisolated static let maxConfirmedPreviewBytes: Int64 = 500 * 1024 * 1024

    @Published private(set) var isPresented = false
    @Published private(set) var items: [PreviewableItem] = []
    @Published private(set) var currentIndex = 0
    @Published private(set) var state: PreviewLoadState = .idle
    @Published var isFullScreen = false

    let reader: RemoteFileReader
    let cache: PreviewCache

    private let limiter = PreviewConcurrencyLimiter(limit: PreviewConstants.maxConcurrentRequests)
    private var activeRequestID = UUID()
    private var activeTask: Task<Void, Never>?
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var onDownloadOriginal: ((PreviewableItem) -> Void)?

    var currentItem: PreviewableItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var canDownloadCurrentOriginal: Bool { currentItem != nil && onDownloadOriginal != nil }
    var canGoPrevious: Bool { currentIndex > 0 }
    var canGoNext: Bool { currentIndex + 1 < items.count }

    init(
        reader: RemoteFileReader = RemoteFileReader(),
        cache: PreviewCache = .shared
    ) {
        self.reader = reader
        self.cache = cache
    }

    func open(
        item: PreviewableItem,
        in list: [PreviewableItem],
        onDownloadOriginal: ((PreviewableItem) -> Void)? = nil
    ) {
        let previewItems = list.isEmpty ? [item] : list
        let index = previewItems.firstIndex(where: { $0.id == item.id }) ?? 0
        self.items = previewItems
        self.currentIndex = index
        self.onDownloadOriginal = onDownloadOriginal
        self.isPresented = true
        startLoad(at: index, forceDownload: false)
    }

    func close() {
        activeRequestID = UUID()
        activeTask?.cancel()
        activeTask = nil
        cancelAllPrefetches()
        isPresented = false
        isFullScreen = false
        state = .idle
        items = []
        currentIndex = 0
        onDownloadOriginal = nil
    }

    func next() {
        guard canGoNext else { return }
        selectIndex(currentIndex + 1)
    }

    func previous() {
        guard canGoPrevious else { return }
        selectIndex(currentIndex - 1)
    }

    func selectIndex(_ index: Int) {
        guard items.indices.contains(index) else { return }
        currentIndex = index
        startLoad(at: index, forceDownload: false)
    }

    func confirmLargeDownload() {
        guard items.indices.contains(currentIndex) else { return }
        startLoad(at: currentIndex, forceDownload: true)
    }

    func retryCurrent() {
        guard items.indices.contains(currentIndex) else { return }
        startLoad(at: currentIndex, forceDownload: false)
    }

    func downloadCurrentOriginal() {
        guard let item = currentItem else { return }
        onDownloadOriginal?(item)
    }

    // MARK: - Pipeline

    private func startLoad(at index: Int, forceDownload: Bool) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        let requestID = UUID()
        activeRequestID = requestID
        activeTask?.cancel()
        prunePrefetches(around: index)
        state = .loading(item: item)

        let reader = self.reader
        let cache = self.cache
        let limiter = self.limiter

        activeTask = Task { [weak self] in
            do {
                let loaded = try await Self.fetchAndDecode(
                    item: item,
                    reader: reader,
                    cache: cache,
                    limiter: limiter,
                    forceDownload: forceDownload
                )
                guard !Task.isCancelled, let self, self.activeRequestID == requestID else { return }
                self.state = .loaded(loaded)
                if loaded.format.kind != .pdf {
                    // Keep the foreground version check immediate. Only speculate
                    // about neighbors once the selection has settled.
                    try await Task.sleep(for: .milliseconds(150))
                    guard self.activeRequestID == requestID, !Task.isCancelled else { return }
                    self.scheduleNeighborPrefetch(around: index)
                }
            } catch is CancellationError {
                return
            } catch PreviewError.cancelled {
                return
            } catch PreviewError.fileTooLarge(let size, let limit) {
                guard let self, self.activeRequestID == requestID else { return }
                self.state = .needsConfirmation(item: item, size: size, limit: limit, isEvictedPlaceholder: false)
            } catch PreviewError.evictedPlaceholder(let size) {
                guard let self, self.activeRequestID == requestID else { return }
                self.state = .needsConfirmation(
                    item: item,
                    size: size,
                    limit: item.format.maxAutoLoadBytes,
                    isEvictedPlaceholder: true
                )
            } catch let error as PreviewError {
                guard let self, self.activeRequestID == requestID else { return }
                let isAuth: Bool
                if case .authorizationRequired = error { isAuth = true } else { isAuth = false }
                self.state = .failed(
                    item: item,
                    message: error.localizedDescription,
                    isAuthorizationError: isAuth
                )
            } catch {
                guard let self, self.activeRequestID == requestID else { return }
                self.state = .failed(item: item, message: error.localizedDescription, isAuthorizationError: false)
            }
        }
    }

    private func scheduleNeighborPrefetch(around index: Int) {
        guard PreviewConstants.prefetchRadius > 0 else { return }
        let offsets = (-PreviewConstants.prefetchRadius...PreviewConstants.prefetchRadius).filter { $0 != 0 }
        for offset in offsets {
            let targetIndex = index + offset
            guard items.indices.contains(targetIndex) else { continue }
            let neighbor = items[targetIndex]
            guard neighbor.format.kind != .pdf, neighbor.archiveContext == nil else { continue }
            if prefetchTasks[neighbor.id] != nil { continue }

            let reader = self.reader
            let cache = self.cache
            let limiter = self.limiter
            prefetchTasks[neighbor.id] = Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.prefetchTasks.removeValue(forKey: neighbor.id)
                    }
                }
                _ = try? await Self.prefetchSmallThumbnail(
                    item: neighbor,
                    reader: reader,
                    cache: cache,
                    limiter: limiter
                )
            }
        }
    }

    private func prunePrefetches(around index: Int) {
        let keepIDs = Set(
            ((index - PreviewConstants.prefetchRadius)...(index + PreviewConstants.prefetchRadius))
                .filter { items.indices.contains($0) }
                .map { items[$0].id }
        )
        for (id, task) in prefetchTasks where !keepIDs.contains(id) {
            task.cancel()
            prefetchTasks.removeValue(forKey: id)
        }
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    nonisolated static func fetchAndDecode(
        item: PreviewableItem,
        reader: RemoteFileReader,
        cache: PreviewCache,
        limiter: PreviewConcurrencyLimiter? = nil,
        forceDownload: Bool
    ) async throws -> PreviewLoadedDocument {
        try Task.checkCancellation()
        if let limiter {
            try await limiter.acquire()
        }
        defer {
            if let limiter {
                Task { await limiter.release() }
            }
        }

        if let archiveContext = item.archiveContext {
            return try await fetchArchiveEntryAndDecode(
                item: item,
                ctx: archiveContext,
                reader: reader,
                cache: cache,
                forceDownload: forceDownload
            )
        }

        let target = item.target
        let meta = try await reader.stat(target)
        try Task.checkCancellation()

        let providerKey = target.providerKey
        let accountKey = target.accountKey
        let normPath = target.normalizedPath
        let versionID = meta.versionID

        // Check LRU PreviewCache first
        if item.format.kind == .pdf {
            if let hit = await cache.get(
                providerID: providerKey,
                accountID: accountKey,
                path: normPath,
                versionID: versionID,
                variant: .pdf
            ) {
                return PreviewLoadedDocument(
                    item: item,
                    format: .pdf,
                    data: hit.data,
                    mimeType: hit.mimeType,
                    originalWidth: hit.width,
                    originalHeight: hit.height,
                    originalSize: hit.originalSize ?? meta.size,
                    bytesTransferred: 0,
                    sourceTier: .cache,
                    pageCount: hit.pageCount
                )
            }
        } else {
            var hit = await cache.get(
                providerID: providerKey,
                accountID: accountKey,
                path: normPath,
                versionID: versionID,
                variant: .screen
            )
            if hit == nil && !forceDownload {
                hit = await cache.get(
                    providerID: providerKey,
                    accountID: accountKey,
                    path: normPath,
                    versionID: versionID,
                    variant: .thumbnail
                )
            }
            if let hit {
                return PreviewLoadedDocument(
                    item: item,
                    format: item.format,
                    data: hit.data,
                    mimeType: hit.mimeType,
                    originalWidth: hit.width,
                    originalHeight: hit.height,
                    originalSize: hit.originalSize ?? meta.size,
                    bytesTransferred: 0,
                    sourceTier: .cache,
                    pageCount: nil
                )
            }
        }

        // For evicted iCloud placeholders, prompt before forcing OS download unless already confirmed
        if meta.isEvictedPlaceholder && !forceDownload {
            if let size = meta.size, size > item.format.maxAutoLoadBytes {
                throw PreviewError.evictedPlaceholder(size: size)
            }
        }

        // PDF flow: bounded download up to 50 MiB (or user-confirmed up to maxConfirmedPreviewBytes)
        if item.format.kind == .pdf {
            let limit = forceDownload ? maxConfirmedPreviewBytes : PreviewConstants.maxAutoPdfBytes
            let result = try await reader.readFull(
                target,
                maxBytes: limit,
                knownMetadata: meta,
                allowEvictedPlaceholderRead: forceDownload
            )
            try Task.checkCancellation()
            let inspected = try await PDFPreviewProvider.inspect(data: result.data)
            await cache.put(
                data: result.data,
                providerID: providerKey,
                accountID: accountKey,
                path: normPath,
                versionID: versionID,
                variant: .pdf,
                mimeType: "application/pdf",
                sourceTier: .fullDownload,
                originalSize: result.totalSize ?? meta.size,
                bytesTransferred: result.bytesTransferred,
                pageCount: inspected.pageCount
            )
            return PreviewLoadedDocument(
                item: item,
                format: .pdf,
                data: result.data,
                mimeType: "application/pdf",
                originalWidth: nil,
                originalHeight: nil,
                originalSize: result.totalSize ?? meta.size,
                bytesTransferred: result.bytesTransferred,
                sourceTier: .fullDownload,
                pageCount: inspected.pageCount
            )
        }

        // Image / RAW 4-tier fetch pipeline
        // Tier 1: Cloud provider thumbnail
        if !forceDownload && target.supportsProviderThumbnail {
            if let thumbData = await reader.fetchProviderThumbnail(
                target,
                metadata: meta,
                maxDimension: PreviewConstants.maxPreviewDimension
            ) {
                if let decoded = try? await ImagePreviewDecoder.decode(
                    data: thumbData,
                    expectedKind: .image,
                    maxDimension: PreviewConstants.maxPreviewDimension
                ) {
                    let transferred = Int64(thumbData.count)
                    await cache.put(
                        data: decoded.encodedData,
                        providerID: providerKey,
                        accountID: accountKey,
                        path: normPath,
                        versionID: versionID,
                        variant: .thumbnail,
                        width: decoded.originalWidth,
                        height: decoded.originalHeight,
                        mimeType: decoded.mimeType,
                        sourceTier: .providerThumbnail,
                        originalSize: meta.size,
                        bytesTransferred: transferred
                    )
                    return PreviewLoadedDocument(
                        item: item,
                        format: item.format,
                        data: decoded.encodedData,
                        mimeType: decoded.mimeType,
                        originalWidth: decoded.originalWidth,
                        originalHeight: decoded.originalHeight,
                        originalSize: meta.size,
                        bytesTransferred: transferred,
                        sourceTier: .providerThumbnail,
                        pageCount: nil
                    )
                }
            }
        }

        try Task.checkCancellation()

        // Tier 2 & Tier 3: Bounded partial range read (512 KiB) for embedded thumbnail or small image
        if !forceDownload && meta.supportsRange && !meta.isEvictedPlaceholder {
            let budget = PreviewConstants.partialReadBudgetBytes
            let desiredLength = meta.size.map { Int(min(Int64(budget), max(1, $0))) } ?? budget
            if let partial = try? await reader.readRange(
                target,
                offset: 0,
                length: desiredLength,
                maxBytes: budget,
                allowEvictedPlaceholderRead: false
            ) {
                let actualTransferred = partial.bytesTransferred
                let isCompleteFile = (meta.size != nil && Int64(partial.data.count) >= meta.size!)

                // Tier 3: if entire small image fit inside the 512 KiB slice, decode full image directly!
                if isCompleteFile,
                   let decoded = try? await ImagePreviewDecoder.decode(
                       data: partial.data,
                       expectedKind: item.format.kind,
                       maxDimension: PreviewConstants.maxPreviewDimension
                   ) {
                    await cache.put(
                        data: decoded.encodedData,
                        providerID: providerKey,
                        accountID: accountKey,
                        path: normPath,
                        versionID: versionID,
                        variant: .screen,
                        width: decoded.originalWidth,
                        height: decoded.originalHeight,
                        mimeType: decoded.mimeType,
                        sourceTier: .partialRead,
                        originalSize: meta.size ?? Int64(partial.data.count),
                        bytesTransferred: actualTransferred
                    )
                    return PreviewLoadedDocument(
                        item: item,
                        format: item.format,
                        data: decoded.encodedData,
                        mimeType: decoded.mimeType,
                        originalWidth: decoded.originalWidth,
                        originalHeight: decoded.originalHeight,
                        originalSize: meta.size ?? Int64(partial.data.count),
                        bytesTransferred: actualTransferred,
                        sourceTier: .partialRead,
                        pageCount: nil
                    )
                }

                // Tier 2: extract embedded EXIF / RAW JPEG thumbnail from partial bytes
                if let embedded = EmbeddedThumbnailExtractor.extractJPEG(from: partial.data),
                   let decoded = try? await ImagePreviewDecoder.decode(
                       data: embedded,
                       expectedKind: .image,
                       maxDimension: PreviewConstants.maxPreviewDimension
                   ) {
                    await cache.put(
                        data: decoded.encodedData,
                        providerID: providerKey,
                        accountID: accountKey,
                        path: normPath,
                        versionID: versionID,
                        variant: .thumbnail,
                        width: decoded.originalWidth,
                        height: decoded.originalHeight,
                        mimeType: decoded.mimeType,
                        sourceTier: .embeddedThumbnail,
                        originalSize: meta.size,
                        bytesTransferred: actualTransferred
                    )
                    return PreviewLoadedDocument(
                        item: item,
                        format: item.format,
                        data: decoded.encodedData,
                        mimeType: decoded.mimeType,
                        originalWidth: decoded.originalWidth,
                        originalHeight: decoded.originalHeight,
                        originalSize: meta.size,
                        bytesTransferred: actualTransferred,
                        sourceTier: .embeddedThumbnail,
                        pageCount: nil
                    )
                }
            }
        }

        try Task.checkCancellation()

        // Tier 4: Full original download within limit (25 MiB default, or up to confirmed cap)
        let limit = forceDownload ? maxConfirmedPreviewBytes : PreviewConstants.maxAutoImageBytes
        let full = try await reader.readFull(
            target,
            maxBytes: limit,
            knownMetadata: meta,
            allowEvictedPlaceholderRead: forceDownload
        )
        try Task.checkCancellation()

        let decoded = try await ImagePreviewDecoder.decode(
            data: full.data,
            expectedKind: item.format.kind,
            maxDimension: PreviewConstants.maxPreviewDimension
        )
        let sourceTier: PreviewSourceTier = {
            if case .local = target { return .localDirect }
            return .fullDownload
        }()
        await cache.put(
            data: decoded.encodedData,
            providerID: providerKey,
            accountID: accountKey,
            path: normPath,
            versionID: versionID,
            variant: .screen,
            width: decoded.originalWidth,
            height: decoded.originalHeight,
            mimeType: decoded.mimeType,
            sourceTier: sourceTier,
            originalSize: full.totalSize ?? meta.size,
            bytesTransferred: full.bytesTransferred
        )
        return PreviewLoadedDocument(
            item: item,
            format: item.format,
            data: decoded.encodedData,
            mimeType: decoded.mimeType,
            originalWidth: decoded.originalWidth,
            originalHeight: decoded.originalHeight,
            originalSize: full.totalSize ?? meta.size,
            bytesTransferred: full.bytesTransferred,
            sourceTier: sourceTier,
            pageCount: nil
        )
    }

    private nonisolated static func fetchArchiveEntryAndDecode(
        item: PreviewableItem,
        ctx: ArchivePreviewContext,
        reader: RemoteFileReader,
        cache: PreviewCache,
        forceDownload: Bool
    ) async throws -> PreviewLoadedDocument {
        let entry = ctx.entry
        let archiveTarget = ctx.archiveTarget
        let providerKey = archiveTarget.providerKey
        let accountKey = archiveTarget.accountKey
        let cachePath = "\(archiveTarget.normalizedPath)#entry:\(entry.id)"
        let versionID = ctx.archiveIndex.versionToken.value
        let isPDF = item.format.kind == .pdf

        // 1. Check PreviewCache keyed by (provider, account, archivePath + entryID, archiveVersionID)
        if let hit = await cache.get(
            providerID: providerKey,
            accountID: accountKey,
            path: cachePath,
            versionID: versionID,
            variant: isPDF ? .pdf : .screen
        ) {
            return PreviewLoadedDocument(
                item: item,
                format: item.format,
                data: hit.data,
                mimeType: hit.mimeType,
                originalWidth: hit.width,
                originalHeight: hit.height,
                originalSize: hit.originalSize ?? Int64(exactly: entry.uncompressedSize),
                bytesTransferred: 0,
                sourceTier: .cache,
                pageCount: hit.pageCount
            )
        }

        // 2. Enforce 25 MiB image / 50 MiB PDF automatic limit against BOTH compressed & uncompressed sizes
        let autoLimit = item.format.maxAutoLoadBytes
        let guardedSize = max(entry.compressedSize, entry.uncompressedSize)
        if !forceDownload && guardedSize > UInt64(autoLimit) {
            throw PreviewError.fileTooLarge(
                size: Int64(min(guardedSize, UInt64(Int64.max))),
                limit: autoLimit
            )
        }
        let maxCap = forceDownload ? UInt64(maxConfirmedPreviewBytes) : UInt64(autoLimit)
        if guardedSize > maxCap {
            throw PreviewError.fileTooLarge(
                size: Int64(min(guardedSize, UInt64(Int64.max))),
                limit: Int64(maxCap)
            )
        }

        // 3. Extract single entry via streaming range read & CRC32 verification
        let extractionEngine = ArchiveExtractionEngine(
            reader: reader,
            maxSingleFileBytes: maxCap
        )
        let (entryData, transferred) = try await extractionEngine.extractEntryData(
            index: ctx.archiveIndex,
            entry: entry,
            target: archiveTarget,
            maxUncompressedBytes: maxCap,
            indexCache: .shared
        )
        try Task.checkCancellation()

        if isPDF {
            let inspected = try await PDFPreviewProvider.inspect(data: entryData)
            await cache.put(
                data: entryData,
                providerID: providerKey,
                accountID: accountKey,
                path: cachePath,
                versionID: versionID,
                variant: .pdf,
                mimeType: "application/pdf",
                sourceTier: .fullDownload,
                originalSize: Int64(exactly: entry.uncompressedSize),
                bytesTransferred: transferred,
                pageCount: inspected.pageCount
            )
            return PreviewLoadedDocument(
                item: item,
                format: .pdf,
                data: entryData,
                mimeType: "application/pdf",
                originalWidth: nil,
                originalHeight: nil,
                originalSize: Int64(exactly: entry.uncompressedSize),
                bytesTransferred: transferred,
                sourceTier: .fullDownload,
                pageCount: inspected.pageCount
            )
        } else {
            let decoded = try await ImagePreviewDecoder.decode(
                data: entryData,
                expectedKind: item.format.kind,
                maxDimension: PreviewConstants.maxPreviewDimension
            )
            await cache.put(
                data: decoded.encodedData,
                providerID: providerKey,
                accountID: accountKey,
                path: cachePath,
                versionID: versionID,
                variant: .screen,
                width: decoded.originalWidth,
                height: decoded.originalHeight,
                mimeType: decoded.mimeType,
                sourceTier: .fullDownload,
                originalSize: Int64(exactly: entry.uncompressedSize),
                bytesTransferred: transferred
            )
            return PreviewLoadedDocument(
                item: item,
                format: item.format,
                data: decoded.encodedData,
                mimeType: decoded.mimeType,
                originalWidth: decoded.originalWidth,
                originalHeight: decoded.originalHeight,
                originalSize: Int64(exactly: entry.uncompressedSize),
                bytesTransferred: transferred,
                sourceTier: .fullDownload,
                pageCount: nil
            )
        }
    }

    /// Prefetches ONLY small thumbnails (Cache, Provider Thumbnail, or <= 512 KiB embedded thumbnail).
    /// Never triggers full downloads of large originals or PDFs.
    nonisolated static func prefetchSmallThumbnail(
        item: PreviewableItem,
        reader: RemoteFileReader,
        cache: PreviewCache,
        limiter: PreviewConcurrencyLimiter
    ) async throws {
        guard item.format.kind != .pdf else { return }
        try await limiter.acquire()
        defer { Task { await limiter.release() } }

        if item.archiveContext != nil {
            // Prefetch only applies to lightweight provider/embedded thumbnails;
            // do not pre-extract compressed archive entries ahead of user navigation.
            return
        }

        let target = item.target
        let meta = try await reader.stat(target)
        let providerKey = target.providerKey
        let accountKey = target.accountKey
        let normPath = target.normalizedPath
        let versionID = meta.versionID

        if await cache.get(
            providerID: providerKey,
            accountID: accountKey,
            path: normPath,
            versionID: versionID,
            variant: .thumbnail
        ) != nil {
            return
        }
        if await cache.get(
            providerID: providerKey,
            accountID: accountKey,
            path: normPath,
            versionID: versionID,
            variant: .screen
        ) != nil {
            return
        }

        if target.supportsProviderThumbnail,
           let thumbData = await reader.fetchProviderThumbnail(
               target,
               metadata: meta,
               maxDimension: PreviewConstants.maxPreviewDimension
           ),
           let decoded = try? await ImagePreviewDecoder.decode(
               data: thumbData,
               expectedKind: .image,
               maxDimension: PreviewConstants.maxPreviewDimension
           ) {
            await cache.put(
                data: decoded.encodedData,
                providerID: providerKey,
                accountID: accountKey,
                path: normPath,
                versionID: versionID,
                variant: .thumbnail,
                width: decoded.originalWidth,
                height: decoded.originalHeight,
                mimeType: decoded.mimeType,
                sourceTier: .providerThumbnail,
                originalSize: meta.size,
                bytesTransferred: Int64(thumbData.count)
            )
            return
        }

        if meta.supportsRange && !meta.isEvictedPlaceholder {
            let budget = PreviewConstants.partialReadBudgetBytes
            let desiredLength = meta.size.map { Int(min(Int64(budget), max(1, $0))) } ?? budget
            if let partial = try? await reader.readRange(
                target,
                offset: 0,
                length: desiredLength,
                maxBytes: budget,
                allowEvictedPlaceholderRead: false
            ) {
                let candidateData: Data? = {
                    if let size = meta.size, Int64(partial.data.count) >= size {
                        return partial.data
                    }
                    return EmbeddedThumbnailExtractor.extractJPEG(from: partial.data)
                }()
                if let candidateData,
                   let decoded = try? await ImagePreviewDecoder.decode(
                       data: candidateData,
                       expectedKind: item.format.kind,
                       maxDimension: PreviewConstants.maxPreviewDimension
                   ) {
                    await cache.put(
                        data: decoded.encodedData,
                        providerID: providerKey,
                        accountID: accountKey,
                        path: normPath,
                        versionID: versionID,
                        variant: .thumbnail,
                        width: decoded.originalWidth,
                        height: decoded.originalHeight,
                        mimeType: decoded.mimeType,
                        sourceTier: .embeddedThumbnail,
                        originalSize: meta.size,
                        bytesTransferred: partial.bytesTransferred
                    )
                }
            }
        }
    }
}
