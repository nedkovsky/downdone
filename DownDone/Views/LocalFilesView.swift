import SwiftUI

struct LocalFilesView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var previewService: PreviewService

    private struct Location {
        let folder: URL
        let root: URL
        let disk: LocalDisk?
    }

    private enum Listing: Sendable {
        case loading
        case disks([LocalDisk])
        case folder([LocalFileEntry])
        case unavailable
    }

    @State private var location: Location?
    @State private var listing = Listing.loading
    @State private var refreshID = UUID()
    @State private var selectedEntryID: URL?
    @State private var spaceKeyMonitor: Any?
    @StateObject private var archiveViewModel = ArchiveBrowserViewModel()
    @State private var openedLocalZip: LocalFileEntry?

    var body: some View {
        Group {
            if archiveViewModel.isActive, let location {
                ArchiveBrowserView(
                    viewModel: archiveViewModel,
                    parentBreadcrumbs: localBreadcrumbs(for: location),
                    onSelectParentBreadcrumb: { crumb in
                        archiveViewModel.close()
                        openedLocalZip = nil
                        if crumb.id == "__disks__" {
                            browse(nil)
                        } else {
                            let targetURL = URL(fileURLWithPath: crumb.id, isDirectory: true)
                            browse(Location(folder: targetURL, root: location.root, disk: location.disk))
                        }
                    },
                    onExitArchive: {
                        archiveViewModel.close()
                        openedLocalZip = nil
                    },
                    onDownloadEntireArchive: {
                        if let entry = openedLocalZip {
                            NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                        }
                    },
                    onExtractEntries: { entries in
                        extractLocalArchiveEntries(entries)
                    },
                    onPreviewEntry: { entry, index, target in
                        openLocalArchivePreview(entry, index: index, target: target)
                    }
                )
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if let location {
                        folderHeader(location)
                    }
                    switch listing {
                    case .loading:
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .unavailable:
                        ContentUnavailableView {
                            Label(L10n.t("Could not open this folder."), systemImage: "exclamationmark.triangle")
                        } description: {
                            EmptyView()
                        } actions: {
                            Button(L10n.t("Refresh"), systemImage: "arrow.clockwise", action: refresh)
                        }
                    case .disks(let disks):
                        diskList(disks)
                    case .folder(let entries):
                        if entries.isEmpty {
                            ContentUnavailableView(L10n.t("Folder is empty"), systemImage: "folder")
                        } else {
                            fileList(entries)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: refreshID) { await load(location: location) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in refresh() }
        .onAppear { installSpaceMonitor() }
        .onDisappear { removeSpaceMonitor() }
    }

    private func diskList(_ disks: [LocalDisk]) -> some View {
        List {
            Button {
                let home = FileManager.default.homeDirectoryForCurrentUser
                browse(Location(folder: home, root: URL(fileURLWithPath: "/", isDirectory: true), disk: nil))
            } label: {
                Label(L10n.t("Home folder"), systemImage: "house")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ForEach(disks) { disk in
                Button {
                    browse(Location(folder: disk.url, root: disk.url, disk: disk))
                } label: {
                    HStack {
                        Label(disk.name, systemImage: disk.isExternal ? "externaldrive" : "internaldrive")
                        Spacer()
                        if let available = disk.freeBytes {
                            Text(L10n.f("%@ free", ByteCountFormatter.string(fromByteCount: available, countStyle: .file)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.inset)
    }

    private func folderHeader(_ location: Location) -> some View {
        let folder = location.folder
        return HStack(spacing: 8) {
            Button {
                let parent = folder.deletingLastPathComponent()
                if folder.standardizedFileURL.path == location.root.standardizedFileURL.path || parent.path == folder.path {
                    browse(nil)
                } else {
                    browse(Location(folder: parent, root: location.root, disk: location.disk))
                }
            } label: {
                Label(L10n.t("Back"), systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
            }
            .help(L10n.t("Back"))

            Text(folder.path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .layoutPriority(1)

            Spacer(minLength: 0)
            if currentFolderEntries.contains(where: { !$0.isDirectory && PreviewFormat.isSupported(fileName: $0.name) }) {
                Button {
                    previewSelectedLocal()
                } label: {
                    Label(L10n.t("Preview"), systemImage: "eye")
                        .labelStyle(.iconOnly)
                }
                .help(L10n.t("Preview"))
                .disabled(selectedPreviewEntry == nil)
            }
            Button(L10n.t("Refresh"), systemImage: "arrow.clockwise", action: refresh)
                .labelStyle(.iconOnly)
                .help(L10n.t("Refresh"))
            Button(L10n.t("Show in Finder"), systemImage: "folder") {
                guard validateOpen(location) else { return }
                NSWorkspace.shared.open(folder)
            }
            .labelStyle(.iconOnly)
            .help(L10n.t("Show in Finder"))
            .disabled(!canOpen)
        }
    }

    private func fileList(_ entries: [LocalFileEntry]) -> some View {
        List(entries, selection: $selectedEntryID) { item in
            let isZip = !item.isDirectory && item.name.lowercased().hasSuffix(".zip")
            HStack {
                Label(item.name, systemImage: item.isDirectory ? "folder" : (isZip ? "doc.zipper" : "doc"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isZip {
                    Text("ZIP")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 8)
                if let size = item.size {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .tag(item.id)
            .onTapGesture(count: 2) {
                guard let location, validateOpen(location) else { return }
                if item.isDirectory {
                    browse(Location(folder: item.url, root: location.root, disk: location.disk))
                } else if isZip {
                    openLocalZip(item)
                } else {
                    NSWorkspace.shared.open(item.url)
                }
            }
            .contextMenu {
                if isZip {
                    Button {
                        openLocalZip(item)
                    } label: {
                        Label(L10n.t("Open archive"), systemImage: "doc.zipper")
                    }
                    Divider()
                } else if !item.isDirectory && PreviewFormat.isSupported(fileName: item.name) {
                    Button {
                        openLocalPreview(item)
                    } label: {
                        Label(L10n.t("Preview"), systemImage: "eye")
                    }
                    Divider()
                }
                Button(item.isDirectory ? L10n.t("Open") : L10n.t("Open in Default App")) {
                    guard let location, validateOpen(location) else { return }
                    if item.isDirectory {
                        browse(Location(folder: item.url, root: location.root, disk: location.disk))
                    } else {
                        NSWorkspace.shared.open(item.url)
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private func localBreadcrumbs(for location: Location) -> [ArchiveParentBreadcrumb] {
        var result = [
            ArchiveParentBreadcrumb(id: "__disks__", title: location.disk?.name ?? L10n.t("Local Disks"))
        ]
        if location.folder.standardizedFileURL.path != location.root.standardizedFileURL.path {
            result.append(ArchiveParentBreadcrumb(id: location.folder.path, title: location.folder.lastPathComponent))
        }
        return result
    }

    private func openLocalZip(_ entry: LocalFileEntry) {
        openedLocalZip = entry
        archiveViewModel.setReaderProvider { RemoteFileReader() }
        archiveViewModel.openArchive(
            target: .local(url: entry.url, accountID: "local"),
            archiveName: entry.name,
            knownSize: entry.size
        )
    }

    private var canOpen: Bool {
        if case .folder = listing { return true }
        return false
    }

    private func validateOpen(_ location: Location) -> Bool {
        guard canOpen else { return false }
        guard Self.isMounted(location) else {
            refresh()
            return false
        }
        return true
    }

    nonisolated private static func isMounted(_ location: Location) -> Bool {
        guard let disk = location.disk else { return true }
        return LocalStorage.isStillMounted(disk)
    }

    private func browse(_ location: Location?) {
        self.selectedEntryID = nil
        self.location = location
        refresh()
    }

    private var currentFolderEntries: [LocalFileEntry] {
        if case .folder(let entries) = listing { return entries }
        return []
    }

    private var selectedPreviewEntry: LocalFileEntry? {
        guard let selectedEntryID else { return nil }
        return currentFolderEntries.first {
            $0.id == selectedEntryID && !$0.isDirectory && PreviewFormat.isSupported(fileName: $0.name)
        }
    }

    private func previewSelectedLocal() {
        guard let entry = selectedPreviewEntry else { return }
        openLocalPreview(entry)
    }

    private func openLocalPreview(_ entry: LocalFileEntry) {
        let previewItems = currentFolderEntries.compactMap { PreviewableItem.fromLocalEntry($0) }
        guard let target = previewItems.first(where: { $0.localURL == entry.url }) else { return }
        previewService.open(item: target, in: previewItems) { chosen in
            if let url = chosen.localURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    private func extractLocalArchiveEntries(_ entries: [ArchiveEntry]) {
        guard let zip = openedLocalZip else { return }
        ArchiveExtractionUI.enqueueExtraction(
            entries: entries,
            viewModel: archiveViewModel,
            accountID: "local",
            remoteName: "",
            providerID: .local,
            archivePath: zip.url.path,
            archiveParentPath: zip.url.deletingLastPathComponent().path,
            downloads: downloads
        )
    }

    private func openLocalArchivePreview(_ entry: ArchiveEntry, index: ArchiveIndex, target: RemoteFileTarget) {
        let previewItems = archiveViewModel.visibleEntries.compactMap {
            PreviewableItem.fromArchiveEntry($0, in: index, target: target)
        }
        let chosen = PreviewableItem.fromArchiveEntry(entry, in: index, target: target)
            ?? previewItems.first
        guard let chosen else { return }
        let list = previewItems.contains(where: { $0.id == chosen.id }) ? previewItems : [chosen]
        previewService.open(item: chosen, in: list) { downloadedItem in
            guard let archiveEntry = downloadedItem.archiveContext?.entry else { return }
            extractLocalArchiveEntries([archiveEntry])
        }
    }

    private func installSpaceMonitor() {
        removeSpaceMonitor()
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 49,
                  !previewService.isPresented,
                  NSApp.modalWindow == nil,
                  let window = NSApp.keyWindow,
                  !(window.firstResponder is NSTextView) else {
                return event
            }
            if archiveViewModel.isActive,
               case .open(let index) = archiveViewModel.state,
               let target = archiveViewModel.target,
               let entry = archiveViewModel.selectedPreviewableEntry {
                openLocalArchivePreview(entry, index: index, target: target)
                return nil
            }
            if !archiveViewModel.isActive, let entry = selectedPreviewEntry {
                openLocalPreview(entry)
                return nil
            }
            return event
        }
    }

    private func removeSpaceMonitor() {
        if let spaceKeyMonitor {
            NSEvent.removeMonitor(spaceKeyMonitor)
            self.spaceKeyMonitor = nil
        }
    }

    private func refresh() {
        listing = .loading
        refreshID = UUID()
    }

    private func load(location: Location?) async {
        let worker = Task.detached(priority: .userInitiated) { () -> Listing in
            guard let location else { return .disks(LocalStorage.mountedDisks()) }
            guard Self.isMounted(location), let files = try? LocalStorage.entries(in: location.folder) else {
                return .unavailable
            }
            return .folder(files)
        }
        let next = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        listing = next
    }
}
