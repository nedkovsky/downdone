import AppKit
import SwiftUI

struct StorageBrowserView: View {
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject var viewModel: StorageBrowserViewModel
    var onOpenSettings: () -> Void = {}

    @State private var selection: Set<StorageItem.ID> = []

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
