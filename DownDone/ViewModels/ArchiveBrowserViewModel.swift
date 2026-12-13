import Combine
import Foundation

enum ArchiveSortField: String, CaseIterable, Identifiable {
    case name
    case uncompressedSize
    case compressedSize
    case type
    case modified

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return L10n.t("Name")
        case .uncompressedSize: return L10n.t("Original size")
        case .compressedSize: return L10n.t("In archive")
        case .type: return L10n.t("Type")
        case .modified: return L10n.t("Modified")
        }
    }
}

struct ArchiveParentBreadcrumb: Identifiable, Hashable {
    let id: String
    let title: String
}

enum ArchiveBrowserState: Equatable {
    case idle
    case loading(archiveName: String, estimatedSize: Int64?, bytesLoaded: Int64)
    case unsupported(archiveName: String, size: Int64?, reason: String)
    case failed(archiveName: String, message: String)
    case open(ArchiveIndex)
}

@MainActor
final class ArchiveBrowserViewModel: ObservableObject {
    @Published private(set) var state: ArchiveBrowserState = .idle
    @Published private(set) var target: RemoteFileTarget?
    @Published private(set) var archiveName: String = ""
    @Published var currentFolder: String = "" {
        didSet {
            if currentFolder != oldValue {
                selectedIDs.removeAll()
            }
        }
    }
    @Published var searchQuery: String = ""
    @Published var sortField: ArchiveSortField = .name
    @Published var sortAscending: Bool = true
    @Published var selectedEncoding: ArchiveFilenameEncoding = .auto
    @Published var selectedIDs: Set<String> = []
    @Published private(set) var lastMetrics = TransferMetrics()
    @Published private(set) var loadedFromCache = false

    var selectedPreviewableEntry: ArchiveEntry? {
        visibleEntries.first {
            selectedIDs.contains($0.id)
                && !$0.isDirectory
                && PreviewFormat.isSupported(fileName: $0.name)
        }
    }

    private var openTask: Task<Void, Never>?
    private var readerProvider: @Sendable () -> RemoteFileReader

    init(readerProvider: @escaping @Sendable () -> RemoteFileReader = { RemoteFileReader() }) {
        self.readerProvider = readerProvider
    }

    var isActive: Bool {
        if case .idle = state { return false }
        return true
    }

    var openedIndex: ArchiveIndex? {
        if case .open(let index) = state { return index }
        return nil
    }

    var archiveBreadcrumbs: [String] {
        currentFolder
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
    }

    var canGoUpInsideArchive: Bool {
        !currentFolder.isEmpty
    }

    var visibleEntries: [ArchiveEntry] {
        guard case .open(let index) = state else { return [] }
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [ArchiveEntry] = trimmedSearch.isEmpty
            ? index.items(in: currentFolder)
            : index.search(query: trimmedSearch)

        return base.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            let cmp: ComparisonResult
            switch sortField {
            case .name:
                cmp = lhs.name.localizedStandardCompare(rhs.name)
            case .uncompressedSize:
                cmp = lhs.uncompressedSize == rhs.uncompressedSize
                    ? lhs.name.localizedStandardCompare(rhs.name)
                    : (lhs.uncompressedSize < rhs.uncompressedSize ? .orderedAscending : .orderedDescending)
            case .compressedSize:
                cmp = lhs.compressedSize == rhs.compressedSize
                    ? lhs.name.localizedStandardCompare(rhs.name)
                    : (lhs.compressedSize < rhs.compressedSize ? .orderedAscending : .orderedDescending)
            case .type:
                let lt = Self.typeLabel(for: lhs)
                let rt = Self.typeLabel(for: rhs)
                let tCmp = lt.localizedStandardCompare(rt)
                cmp = tCmp == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : tCmp
            case .modified:
                let ld = lhs.modified ?? .distantPast
                let rd = rhs.modified ?? .distantPast
                cmp = ld == rd
                    ? lhs.name.localizedStandardCompare(rhs.name)
                    : (ld < rd ? .orderedAscending : .orderedDescending)
            }
            return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    var selectionSummary: ArchiveSelectionSummary {
        guard case .open(let index) = state else {
            return ArchiveSelectionSummary(
                selectedFileCount: 0,
                totalFileCount: 0,
                compressedBytes: 0,
                uncompressedBytes: 0,
                selectedFolderCount: 0
            )
        }
        return index.selectionSummary(selectedIDs: selectedIDs)
    }

    func setReaderProvider(_ provider: @escaping @Sendable () -> RemoteFileReader) {
        self.readerProvider = provider
    }

    func openArchive(target: RemoteFileTarget, archiveName: String, knownSize: Int64?) {
        openTask?.cancel()
        self.target = target
        self.archiveName = archiveName
        self.currentFolder = ""
        self.searchQuery = ""
        self.selectedIDs.removeAll()
        self.lastMetrics = TransferMetrics()
        self.loadedFromCache = false
        self.state = .loading(archiveName: archiveName, estimatedSize: knownSize, bytesLoaded: 0)

        let encoding = selectedEncoding
        let fileReader = readerProvider()
        let zipReader = ZIPArchiveReader(reader: fileReader)

        openTask = Task { [weak self] in
            guard let vm = self else { return }
            do {
                let result = try await zipReader.openIndex(
                    target: target,
                    archiveName: archiveName,
                    encoding: encoding,
                    cache: .shared
                ) { loaded, _ in
                    Task { @MainActor [weak vm] in
                        guard let vm,
                              case .loading(let name, let est, _) = vm.state,
                              name == archiveName else { return }
                        vm.state = .loading(archiveName: name, estimatedSize: est, bytesLoaded: loaded)
                    }
                }
                guard !Task.isCancelled else { return }
                vm.lastMetrics = result.metrics
                vm.loadedFromCache = result.loadedFromCache
                vm.selectedEncoding = result.index.encoding
                vm.state = .open(result.index)
            } catch is CancellationError {
                if case .loading = vm.state {
                    vm.close()
                }
            } catch ArchiveError.cancelled {
                if case .loading = vm.state {
                    vm.close()
                }
            } catch ArchiveError.unsupportedSource(let size, let reason) {
                guard !Task.isCancelled else { return }
                vm.state = .unsupported(archiveName: archiveName, size: size ?? knownSize, reason: reason)
            } catch {
                guard !Task.isCancelled else { return }
                vm.state = .failed(archiveName: archiveName, message: error.localizedDescription)
            }
        }
    }

    func cancelOpen() {
        openTask?.cancel()
        openTask = nil
        close()
    }

    func refresh() {
        guard let target else { return }
        openArchive(target: target, archiveName: archiveName, knownSize: openedIndex.map { Int64($0.fileSize) })
    }

    func close() {
        openTask?.cancel()
        openTask = nil
        state = .idle
        target = nil
        archiveName = ""
        currentFolder = ""
        searchQuery = ""
        selectedIDs.removeAll()
    }

    func openFolder(_ entry: ArchiveEntry) {
        guard entry.isDirectory else { return }
        searchQuery = ""
        currentFolder = entry.path
    }

    func navigateToFolder(_ path: String) {
        searchQuery = ""
        currentFolder = ArchiveIndex.normalizeDisplayFolder(path)
    }

    /// Steps up one directory inside the archive; returns `false` if already at root
    /// so the parent container can return to the enclosing storage folder.
    func goUp() -> Bool {
        if !searchQuery.isEmpty {
            searchQuery = ""
            return true
        }
        guard !currentFolder.isEmpty else { return false }
        var parts = archiveBreadcrumbs
        parts.removeLast()
        currentFolder = parts.joined(separator: "/")
        return true
    }

    func selectAllVisible() {
        selectedIDs.formUnion(visibleEntries.map(\.id))
    }

    func clearSelection() {
        selectedIDs.removeAll()
    }

    func applyEncoding(_ encoding: ArchiveFilenameEncoding) {
        selectedEncoding = encoding
        guard case .open(let index) = state else { return }
        let updated = index.redecoded(encoding: encoding)
        selectedIDs.removeAll()
        state = .open(updated)
    }

    func selectedEntriesForExtraction() -> [ArchiveEntry] {
        guard case .open(let index) = state else { return [] }
        return index.expandedEntries(for: selectedIDs)
    }

    func folderEntriesForExtraction(_ folder: ArchiveEntry) -> [ArchiveEntry] {
        guard case .open(let index) = state, folder.isDirectory else { return [] }
        return index.expandedEntries(for: [folder.id])
    }

    func allEntriesForExtraction() -> [ArchiveEntry] {
        guard case .open(let index) = state else { return [] }
        return index.entries
    }

    static func typeLabel(for entry: ArchiveEntry) -> String {
        if entry.isDirectory { return L10n.t("Folder") }
        let ext = (entry.name as NSString).pathExtension.uppercased()
        if !ext.isEmpty { return ext }
        return L10n.t("File")
    }
}
