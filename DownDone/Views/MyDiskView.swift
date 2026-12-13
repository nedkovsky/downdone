import AppKit
import SwiftUI

struct StorageBrowserView: View {
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject var viewModel: StorageBrowserViewModel
    var onOpenSettings: () -> Void = {}

    @State private var selection: Set<StorageItem.ID> = []
    @State private var uploadNotice: String?
    @State private var seenCompletedUploadIDs: Set<UUID> = []

    var body: some View {
        Group {
            if viewModel.connection != nil {
                browserContent
            } else {
                ContentUnavailableView {
                    Label(L10n.t("No storage selected"), systemImage: "externaldrive")
                } description: {
                    Text(L10n.t("Select a storage in the Storages section or add a new one."))
                }
            }
        }
        .navigationTitle(viewModel.connection?.displayName ?? L10n.t("Storage"))
        .task(id: viewModel.connection?.id) {
            await viewModel.loadInitial()
        }
        .onChange(of: viewModel.connection?.id) { _, _ in
            selection = []
            rememberExistingUploadCompletions()
        }
        .onChange(of: viewModel.currentPath) { _, _ in
            selection = []
        }
        .onChange(of: viewModel.items) { _, items in
            selection = selection.intersection(Set(items.map(\.id)))
        }
        .onChange(of: downloads.jobs) { _, _ in
            refreshAfterCompletedUploads()
        }
        .onAppear {
            rememberExistingUploadCompletions()
        }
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
                    allowOverwrite: allowOverwrite
                )
            )
        }

        guard !requests.isEmpty else { return }
        downloads.enqueue(requests)
        selection = []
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
