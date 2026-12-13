import AppKit
import SwiftUI

struct StorageBrowserView: View {
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject var viewModel: StorageBrowserViewModel
    var onOpenSettings: () -> Void = {}

    @State private var selection: Set<StorageItem.ID> = []
    @State private var planRequest: CloudPlanRequest?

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
        }
        .onChange(of: viewModel.currentPath) { _, _ in
            selection = []
        }
        .onChange(of: viewModel.items) { _, items in
            selection = selection.intersection(Set(items.map(\.id)))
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
