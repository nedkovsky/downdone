import AppKit
import SwiftUI

struct StorageBrowserView: View {
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var previewService: PreviewService
    @ObservedObject var viewModel: StorageBrowserViewModel
    var onOpenSettings: () -> Void = {}

    @State private var selection: Set<StorageItem.ID> = []
    @State private var uploadNotice: String?
    @State private var seenCompletedUploadIDs: Set<UUID> = []
    @State private var planRequest: CloudPlanRequest?
    @State private var spaceKeyMonitor: Any?
    @StateObject private var archiveViewModel = ArchiveBrowserViewModel()
    @State private var openedArchiveItem: StorageItem?

    var body: some View {
        Group {
            if viewModel.connection != nil {
                if archiveViewModel.isActive {
                    archiveBrowserSection
                } else {
                    browserContent
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.t("No storage selected"), systemImage: "externaldrive")
                } description: {
                    Text(L10n.t("Select a storage in the Storages section or add a new one."))
                }
            }
        }
        .navigationTitle(viewModel.connection?.displayName ?? L10n.t("Storage"))
        .sheet(item: $planRequest) { request in
            CloudDownloadPlanSheet(
                request: request,
                scan: { try await viewModel.scanDownloadPlan(request.items) },
                queue: { entries in try queuePlan(entries, request: request) }
            )
        }
        .task(id: viewModel.connection?.id) {
            await viewModel.loadInitial()
        }
        .onChange(of: viewModel.connection?.id) { _, _ in
            selection = []
            archiveViewModel.close()
            openedArchiveItem = nil
            rememberExistingUploadCompletions()
        }
        .onChange(of: viewModel.currentPath) { _, _ in
            selection = []
            archiveViewModel.close()
            openedArchiveItem = nil
        }
        .onChange(of: viewModel.items) { _, items in
            selection = selection.intersection(Set(items.map(\.id)))
        }
        .onChange(of: downloads.jobs) { _, _ in
            refreshAfterCompletedUploads()
        }
        .onAppear {
            rememberExistingUploadCompletions()
            installSpaceMonitor()
        }
        .onDisappear {
            removeSpaceMonitor()
        }
    }

    private var archiveBrowserSection: some View {
        let parentBreadcrumbs: [ArchiveParentBreadcrumb] = viewModel.breadcrumbs.map {
            ArchiveParentBreadcrumb(id: $0.id, title: $0.title)
        }
        return ArchiveBrowserView(
            viewModel: archiveViewModel,
            parentBreadcrumbs: parentBreadcrumbs,
            onSelectParentBreadcrumb: { crumb in
                archiveViewModel.close()
                openedArchiveItem = nil
                if let target = viewModel.breadcrumbs.first(where: { $0.id == crumb.id }) {
                    Task { await viewModel.navigate(to: target) }
                }
            },
            onExitArchive: {
                archiveViewModel.close()
                openedArchiveItem = nil
            },
            onDownloadEntireArchive: {
                if let item = openedArchiveItem {
                    startDownload([item])
                }
            },
            onExtractEntries: { entries in
                extractOpenedArchiveEntries(entries)
            },
            onPreviewEntry: { entry, index, target in
                openArchiveEntryPreview(entry, index: index, target: target)
            }
        )
    }

    private func openArchiveEntryPreview(_ entry: ArchiveEntry, index: ArchiveIndex, target: RemoteFileTarget) {
        let previewItems = archiveViewModel.visibleEntries.compactMap {
            PreviewableItem.fromArchiveEntry($0, in: index, target: target)
        }
        let chosen = PreviewableItem.fromArchiveEntry(entry, in: index, target: target)
            ?? previewItems.first
        guard let chosen else { return }
        let list = previewItems.contains(where: { $0.id == chosen.id }) ? previewItems : [chosen]
        previewService.open(item: chosen, in: list) { downloadedItem in
            guard let archiveEntry = downloadedItem.archiveContext?.entry else { return }
            extractOpenedArchiveEntries([archiveEntry])
        }
    }

    private func extractOpenedArchiveEntries(_ entries: [ArchiveEntry]) {
        guard let item = openedArchiveItem,
              let connection = viewModel.connection else { return }
        let parentFolder = (item.path as NSString).deletingLastPathComponent
        ArchiveExtractionUI.enqueueExtraction(
            entries: entries,
            viewModel: archiveViewModel,
            accountID: item.accountID,
            remoteName: connection.remoteName ?? "",
            providerID: item.providerID,
            archivePath: item.path,
            archiveParentPath: parentFolder,
            downloads: downloads
        )
    }

    private var browserContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let connection = viewModel.connection {
                    ProviderIcon(providerID: connection.providerID, size: 18)
                        .padding(.leading, 12)
                }
                BrowserHeader(
                    breadcrumbs: viewModel.breadcrumbs,
                    canGoBack: viewModel.canGoBack,
                    isLoading: viewModel.isLoading,
                    itemCount: viewModel.items.count,
                    onBack: { Task { await viewModel.goBack() } },
                    onRefresh: { Task { await viewModel.refresh() } },
                    onSelectBreadcrumb: { breadcrumb in
                        Task { await viewModel.navigate(to: breadcrumb) }
                    }
                )

                Menu {
                    Button {
                        beginUpload(files: true)
                    } label: {
                        Label(L10n.t("Upload Files"), systemImage: "doc.badge.plus")
                    }
                    Button {
                        beginUpload(files: false)
                    } label: {
                        Label(L10n.t("Upload Folder"), systemImage: "folder.badge.plus")
                    }
                } label: {
                    Label(L10n.t("Upload"), systemImage: "arrow.up.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L10n.t("Upload to the current remote folder"))

                Button {
                    previewSelected()
                } label: {
                    Image(systemName: "eye")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedPreviewItem == nil)
                .help(L10n.t("Preview"))

                Button {
                    downloadSelection()
                } label: {
                    Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(selection.isEmpty)
                .help(selection.isEmpty ? L10n.t("Select files or folders to download") : L10n.t("Download selected"))
                .padding(.trailing, 14)
            }

            if let uploadNotice {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(uploadNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        self.uploadNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tertiary)
                    .help(L10n.t("Close"))
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            Divider()

            if let errorMessage = viewModel.errorMessage {
                LoadErrorView(
                    message: errorMessage,
                    backoffState: viewModel.connection.flatMap {
                        accountManager.preflightBackoff(forAccountID: $0.configurationIdentifier)
                    },
                    onRetry: { Task { await viewModel.retry() } },
                    onOpenSettings: onOpenSettings
                )
            } else if viewModel.isLoading && viewModel.items.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(L10n.t("Loading contents…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.loadedOnce && viewModel.items.isEmpty {
                FolderEmptyView()
            } else {
                fileList
            }
        }
    }

    private var fileList: some View {
        List(selection: $selection) {
            ForEach(viewModel.items) { item in
                FileRowView(
                    item: item,
                    onOpen: {
                        Task { await viewModel.open(item) }
                    },
                    onDownload: {
                        downloadFromContextMenu(item)
                    },
                    onPreview: {
                        openPreview(for: item)
                    },
                    onOpenArchive: {
                        openArchive(item)
                    }
                )
                .tag(item.id)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
    }

    // MARK: - Upload

    private func beginUpload(files: Bool) {
        guard let connection = viewModel.connection else { return }
        // Capture the account, destination, and visible conflict set at the
        // moment the user chooses an upload. Authorization may await Keychain
        // and the user can switch accounts or folders meanwhile; the upload
        // must never combine the old account with a new folder listing.
        let parentPath = viewModel.currentPath
        let existingNames = Set(viewModel.items.map(\.name))
        let destination = remoteDisplayPath(connection, path: parentPath)

        let panel = NSOpenPanel()
        panel.title = files ? L10n.t("Upload Files") : L10n.t("Upload Folder")
        panel.message = files
            ? L10n.f("Choose files to upload to “%@”.", destination)
            : L10n.f("Choose a folder to upload to “%@”.", destination)
        panel.prompt = L10n.t("Upload")
        panel.canChooseFiles = files
        panel.canChooseDirectories = !files
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = files
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { @MainActor in
            await enqueueUploads(
                urls: urls,
                connection: connection,
                parentPath: parentPath,
                existingNames: existingNames,
                destination: destination
            )
        }
    }

    private func enqueueUploads(
        urls: [URL],
        connection: StorageConnection,
        parentPath: String,
        existingNames: Set<String>,
        destination: String
    ) async {
        guard let account = accountManager.account(for: connection) else {
            presentUploadError(L10n.t("No storage selected."))
            return
        }
        let authorization = await accountManager.uploadAuthorizationState(for: account)
        switch authorization {
        case .requiresReconnect:
            presentReconnectPrompt()
            return
        case .unsupported:
            presentUploadError(L10n.t("Upload is not available for this account. Reconnect it with write access."))
            return
        case .available, .unknown:
            break
        }

        var validated: [(url: URL, name: String, isDirectory: Bool, destination: String)] = []
        do {
            _ = try UploadPathPolicy.validateRemoteName(account.remoteName)
            for url in urls {
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                try UploadPathPolicy.validateLocalSource(url, isDirectory: isDirectory)
                let name = try UploadPathPolicy.validateItemName(url.lastPathComponent)
                let remotePath = try UploadPathPolicy.destinationRemotePath(
                    parent: parentPath,
                    itemName: name
                )
                validated.append((url, name, isDirectory, remotePath))
            }
        } catch {
            presentUploadError(error.localizedDescription)
            return
        }
        guard !validated.isEmpty else {
            presentUploadError(L10n.t("No files selected for upload."))
            return
        }

        // Use the listing captured when the panel opened: authorization may
        // have awaited Keychain while the user navigated to another folder.
        let conflicting = validated.filter { existingNames.contains($0.name) }
        var overwriteNames: Set<String> = []
        var itemsToUpload = validated
        if !conflicting.isEmpty {
            switch resolveUploadConflict(
                names: conflicting.map(\.name),
                destination: destination
            ) {
            case .cancel:
                return
            case .skip:
                // A folder conflict still uploads its new nested files: the
                // engine copies with `--ignore-existing`. Only conflicting
                // files are skipped as whole items.
                let skippedFiles = Set(conflicting.filter { !$0.isDirectory }.map(\.name))
                itemsToUpload = validated.filter { !skippedFiles.contains($0.name) }
            case .replace:
                // Replacement applies only to items that actually conflicted.
                // A non-conflicting item in the same batch must not overwrite
                // a destination that appeared after this decision.
                overwriteNames = Set(conflicting.map(\.name))
            }
        }
        guard !itemsToUpload.isEmpty else { return }

        let engine: DownloadEngineKind = connection.providerID == .iCloudDrive
            ? .iCloudDrive
            : .rclone
        let requests = itemsToUpload.map { item in
            let size = item.isDirectory
                ? nil
                : (try? item.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                    .flatMap { $0 }
                    .map(Int64.init)
            return DownloadRequest(
                uploadSourceURL: item.url,
                accountID: account.id,
                remoteName: account.remoteName,
                providerID: connection.providerID,
                engineID: engine,
                destinationRemotePath: item.destination,
                name: item.name,
                isDirectory: item.isDirectory,
                expectedSize: size,
                allowOverwrite: overwriteNames.contains(item.name)
            )
        }
        guard !requests.isEmpty else { return }
        let ids = downloads.enqueue(requests)
        guard !ids.isEmpty else { return }
        uploadNotice = L10n.f(
            "Upload queued: %@ → %@",
            requests.count == 1 ? requests[0].name : ItemCountFormatter.string(requests.count),
            destination
        )
    }

    private func remoteDisplayPath(_ connection: StorageConnection, path: String? = nil) -> String {
        let path = path ?? viewModel.currentPath
        if let remote = connection.remoteName, !remote.isEmpty {
            return path.isEmpty ? "\(remote):" : "\(remote):\(path)"
        }
        return path.isEmpty ? connection.displayName : "\(connection.displayName)/\(path)"
    }

    private enum UploadConflictChoice {
        case cancel
        case skip
        case replace
    }

    private func resolveUploadConflict(names: [String], destination: String) -> UploadConflictChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Some files already exist in the destination.")
        alert.informativeText = L10n.f(
            "The following items already exist in “%@”:\n\n%@\n\nReplace overwrites matching files. Skip keeps the cloud files and uploads only new items. Folder uploads protect nested conflicts in the same way.",
            destination,
            names.prefix(8).joined(separator: "\n")
        )
        alert.addButton(withTitle: L10n.t("Cancel All"))
        alert.addButton(withTitle: L10n.t("Skip"))
        let replaceButton = alert.addButton(withTitle: L10n.t("Replace"))
        replaceButton.hasDestructiveAction = true

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .cancel
        case .alertSecondButtonReturn:
            return .skip
        default:
            return .replace
        }
    }

    private func presentReconnectPrompt() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Upload requires additional permissions")
        alert.informativeText = L10n.t(
            "This account was connected with read-only access. Reconnect it and grant write access to upload files. Downloads continue to work."
        )
        alert.addButton(withTitle: L10n.t("Reconnect"))
        alert.addButton(withTitle: L10n.t("Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            onOpenSettings()
        }
    }

    private func presentUploadError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Upload")
        alert.informativeText = message
        alert.addButton(withTitle: L10n.t("Close"))
        alert.runModal()
    }

    private func rememberExistingUploadCompletions() {
        guard let connection = viewModel.connection else {
            seenCompletedUploadIDs = []
            return
        }
        seenCompletedUploadIDs = Set(
            downloads.jobs
                .filter {
                    $0.isUpload
                        && $0.accountID == connection.configurationIdentifier
                        && $0.status == .completed
                }
                .map(\.id)
        )
    }

    private func refreshAfterCompletedUploads() {
        guard let connection = viewModel.connection else { return }
        let newlyCompleted = downloads.jobs.filter {
            $0.isUpload
                && $0.accountID == connection.configurationIdentifier
                && $0.status == .completed
                && !seenCompletedUploadIDs.contains($0.id)
        }
        guard !newlyCompleted.isEmpty else { return }
        seenCompletedUploadIDs.formUnion(newlyCompleted.map(\.id))
        Task { await viewModel.refresh() }
    }

    // MARK: - Download

    private var selectedItems: [StorageItem] {
        viewModel.items.filter { selection.contains($0.id) }
    }

    private func downloadSelection() {
        startDownload(selectedItems)
    }

    private func downloadFromContextMenu(_ item: StorageItem) {
        if selection.contains(item.id) {
            startDownload(selectedItems)
        } else {
            startDownload([item])
        }
    }

    // MARK: - Preview

    private var previewableItems: [PreviewableItem] {
        let connection = viewModel.connection
        let account = connection.flatMap { accountManager.account(for: $0) }
        return viewModel.items.compactMap { item in
            PreviewableItem.fromStorageItem(item, connection: connection, account: account)
        }
    }

    private var selectedPreviewItem: StorageItem? {
        viewModel.items.first {
            selection.contains($0.id)
                && !$0.isDirectory
                && PreviewFormat.isSupported(fileName: $0.name, mimeType: $0.mimeType)
        }
    }

    private func previewSelected() {
        guard let target = selectedPreviewItem else { return }
        openPreview(for: target)
    }

    private func openPreview(for item: StorageItem) {
        let list = previewableItems
        guard let previewItem = list.first(where: { $0.id == item.id }) else { return }
        previewService.open(item: previewItem, in: list) { chosen in
            guard let storageItem = chosen.storageItem else { return }
            startDownload([storageItem])
        }
    }

    private func openArchive(_ item: StorageItem) {
        guard !item.isDirectory, item.name.lowercased().hasSuffix(".zip") else { return }
        let connection = viewModel.connection
        let account = connection.flatMap { accountManager.account(for: $0) }
        let target: RemoteFileTarget
        if item.providerID == .iCloudDrive, let folderURL = account?.folderURL {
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
        let provider = accountManager
        archiveViewModel.setReaderProvider {
            RemoteFileReader(accountProvider: provider)
        }
        openedArchiveItem = item
        archiveViewModel.openArchive(target: target, archiveName: item.name, knownSize: item.size)
    }

    private func installSpaceMonitor() {
        removeSpaceMonitor()
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 49,
                  !previewService.isPresented,
                  planRequest == nil,
                  NSApp.modalWindow == nil,
                  let window = NSApp.keyWindow,
                  !(window.firstResponder is NSTextView) else {
                return event
            }
            if archiveViewModel.isActive,
               case .open(let index) = archiveViewModel.state,
               let target = archiveViewModel.target,
               let entry = archiveViewModel.selectedPreviewableEntry {
                openArchiveEntryPreview(entry, index: index, target: target)
                return nil
            }
            if !archiveViewModel.isActive, let item = selectedPreviewItem {
                openPreview(for: item)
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

    private func startDownload(_ items: [StorageItem]) {
        guard !items.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.title = L10n.t("Download destination")
        panel.message = L10n.t("Choose a destination folder. File names and folder structure will be preserved.")
        panel.prompt = L10n.t("Download")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        if let downloadsDirectory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloadsDirectory
        }
        guard panel.runModal() == .OK, let destinationDirectory = panel.url else { return }

        if items.contains(where: \.isDirectory) {
            planRequest = CloudPlanRequest(items: items, destination: destinationDirectory)
            return
        }

        let external = ExternalDownloadDestination.capture(
            target: destinationDirectory.resolvingSymlinksInPath(), disks: LocalStorage.mountedDisks()
        )
        if let external, external.uuid == nil {
            let alert = NSAlert()
            alert.messageText = ExternalDestinationError.unidentified.localizedDescription
            alert.runModal()
            return
        }
        var requests: [DownloadRequest] = []

        for item in items {
            let destination = destinationDirectory.appendingPathComponent(
                item.name,
                isDirectory: item.isDirectory
            )
            var allowOverwrite = false

            if FileManager.default.fileExists(atPath: destination.path) {
                switch resolveExistingDestination(for: item, at: destination) {
                case .cancel:
                    return
                case .skip:
                    continue
                case .replace:
                    allowOverwrite = true
                }
            }

            requests.append(
                DownloadRequest(
                    accountID: item.accountID,
                    remoteName: item.remoteName,
                    providerID: item.providerID,
                    engineID: item.engineID,
                    resourceType: item.isDirectory ? .folder : .file,
                    sourcePath: item.path,
                    name: item.name,
                    isDirectory: item.isDirectory,
                    expectedSize: item.isDirectory ? nil : item.size,
                    destinationURL: destination,
                    allowOverwrite: allowOverwrite,
                    externalDestination: external?.appending([item.name])
                )
            )
        }

        guard !requests.isEmpty else { return }
        downloads.enqueue(requests)
        selection = []
    }

    private func queuePlan(_ entries: [CloudDownloadPlan.Entry], request: CloudPlanRequest) throws -> Bool {
        let base = request.destination
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard request.volumeMatches, viewModel.connection != nil,
              entries.allSatisfy({ $0.item.connectionID == viewModel.connection?.id }),
              fileManager.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CloudPlanError.unavailable
        }

        let external = request.externalDestination
        if let external {
            guard external.uuid != nil else { throw ExternalDestinationError.unidentified }
            guard entries.allSatisfy({ $0.item.engineID == .rclone || $0.item.engineID == .iCloudDrive }) else {
                throw ExternalDestinationError.unsupported
            }
        }
        var requests: [DownloadRequest] = []
        var folders: Set<URL> = []
        for entry in entries {
            var destination = base
            for component in entry.components {
                destination.appendPathComponent(component)
                if (try? fileManager.destinationOfSymbolicLink(atPath: destination.path)) != nil
                    || (fileManager.fileExists(atPath: destination.path) && !request.isOnSelectedVolume(destination)) {
                    throw CloudPlanError.unavailable
                }
            }
            let item = entry.item
            var targetIsDirectory: ObjCBool = false
            var overwrite = false
            if fileManager.fileExists(atPath: destination.path, isDirectory: &targetIsDirectory) {
                if item.isDirectory && targetIsDirectory.boolValue { continue }
                guard item.isDirectory == targetIsDirectory.boolValue else { throw CloudPlanError.unavailable }
                switch resolveExistingDestination(for: item, at: destination) {
                case .cancel: return false
                case .skip: continue
                case .replace: overwrite = true
                }
            }
            if external == nil {
                folders.insert(item.isDirectory ? destination : destination.deletingLastPathComponent())
                if item.isDirectory { continue }
            }
            requests.append(DownloadRequest(
                accountID: item.accountID, remoteName: item.remoteName, providerID: item.providerID,
                engineID: item.engineID, resourceType: item.isDirectory ? .folder : .file,
                sourcePath: item.path, name: item.name, isDirectory: item.isDirectory,
                expectedSize: item.size, destinationURL: destination, allowOverwrite: overwrite,
                metadata: item.isDirectory ? ["createEmptyFolderOnly": "true"] : [:],
                externalDestination: external?.appending(entry.components)
            ))
        }

        guard request.volumeMatches, CloudDownloadPlan.hasCapacity(
            required: CloudDownloadPlan.requiredBytes(for: entries),
            available: LocalStorage.freeBytes(at: base)
        ) else {
            throw CloudPlanError.unavailable
        }
        for folder in folders {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if !requests.isEmpty { downloads.enqueue(requests) }
        selection = []
        return true
    }

    private enum ExistingDestinationChoice {
        case cancel
        case skip
        case replace
    }

    private func resolveExistingDestination(
        for item: StorageItem,
        at destination: URL
    ) -> ExistingDestinationChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = item.isDirectory ? L10n.t("Folder already exists") : L10n.t("File already exists")

        let detail = item.isDirectory
            ? L10n.f("The folder \"%@\" may already contain partially downloaded data. Replace will update and merge the folder without deleting unrelated files.", item.name)
            : L10n.f("\"%@\" already exists in the selected folder. Replace it?", item.name)
        alert.informativeText = L10n.f("%@\n\n%@\n\nCancel All stops the entire operation.", detail, destination.path)

        alert.addButton(withTitle: L10n.t("Cancel All"))
        alert.addButton(withTitle: L10n.t("Skip"))
        let replaceButton = alert.addButton(withTitle: L10n.t("Replace"))
        replaceButton.hasDestructiveAction = true

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .cancel
        case .alertSecondButtonReturn:
            return .skip
        default:
            return .replace
        }
    }
}

private struct CloudPlanRequest: Identifiable {
    let id = UUID()
    let items: [StorageItem]
    let destination: URL
    private let volumeID: AnyHashable?
    let externalDestination: ExternalDownloadDestination?

    init(items: [StorageItem], destination: URL) {
        self.items = items
        self.destination = destination.resolvingSymlinksInPath()
        volumeID = Self.volumeIdentifier(at: self.destination)
        externalDestination = ExternalDownloadDestination.capture(
            target: self.destination, disks: LocalStorage.mountedDisks()
        )
    }

    var volumeMatches: Bool { isOnSelectedVolume(destination) }

    func isOnSelectedVolume(_ url: URL) -> Bool {
        guard let volumeID else { return false }
        return Self.volumeIdentifier(at: url) == volumeID
    }

    private static func volumeIdentifier(at url: URL) -> AnyHashable? {
        let freshURL = URL(fileURLWithPath: url.path, isDirectory: true)
        let values = try? freshURL.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIdentifierKey])
        return values?.volumeUUIDString.map(AnyHashable.init) ?? values?.volumeIdentifier as? AnyHashable
    }
}

private struct CloudDownloadPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: CloudPlanRequest
    let scan: () async throws -> CloudDownloadPlan
    let queue: ([CloudDownloadPlan.Entry]) throws -> Bool

    @State private var plan: CloudDownloadPlan?
    @State private var excluded: Set<String> = []
    @State private var free: Int64?
    @State private var error: String?

    var body: some View {
        let selected = plan?.selected(excluding: excluded) ?? []
        let bytes = CloudDownloadPlan.requiredBytes(for: selected)
        let canQueue = !selected.isEmpty && CloudDownloadPlan.hasCapacity(required: bytes, available: free)
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("Download Plan")).font(.title2.bold())
            Text(request.destination.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let error {
                Text(error).foregroundStyle(.red)
            }
            if let plan {
                Text(ItemCountFormatter.string(selected.filter { !$0.item.isDirectory }.count))
                LabeledContent(L10n.t("Selected size"), value: DownloadFormatter.bytes(bytes) ?? "—")
                LabeledContent(L10n.t("Available space"), value: DownloadFormatter.bytes(free) ?? "—")
                if !canQueue && !selected.isEmpty {
                    Text(L10n.t("Insufficient space or unknown size."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                List(plan.entries) { entry in
                    let coveredByParent = CloudDownloadPlan.isExcluded(
                        entry, by: excluded, parentOnly: true
                    )
                    Toggle(isOn: Binding(
                        get: { !coveredByParent && !excluded.contains(entry.id) },
                        set: { isOn in
                            if isOn { excluded.remove(entry.id) } else { excluded.insert(entry.id) }
                        }
                    )) {
                        Label(entry.item.name, systemImage: entry.item.isDirectory ? "folder" : "doc")
                    }
                    .disabled(coveredByParent)
                    .padding(.leading, CGFloat(entry.components.count - 1) * 13)
                }
            } else if error == nil {
                ProgressView(L10n.t("Loading contents…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button(L10n.t("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("Download")) {
                    do {
                        if try queue(selected) { dismiss() }
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canQueue)
            }
        }
        .padding(24)
        .frame(minWidth: 490, minHeight: 410)
        .task {
            do {
                plan = try await scan()
                free = request.volumeMatches ? LocalStorage.freeBytes(at: request.destination) : nil
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
