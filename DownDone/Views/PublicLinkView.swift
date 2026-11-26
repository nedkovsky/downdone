import AppKit
import SwiftUI

struct PublicLinkView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject var viewModel: PublicLinkViewModel

    @State private var selection: Set<PublicLinkEntry.ID> = []
    @State private var showingBrowser = false
    @State private var showingInsecureBrowserWarning = false
    @State private var pendingInsecureURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            linkBar
            Divider()

            if viewModel.isLoading && viewModel.entries.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(L10n.t("Loading public link contents…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage = viewModel.errorMessage, viewModel.entries.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("Unable to open link"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                        .textSelection(.enabled)
                } actions: {
                    Button(L10n.t("Retry")) {
                        Task { await viewModel.openLink() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(L10n.t("Clear")) {
                        viewModel.linkText = ""
                        viewModel.reset()
                    }
                }
            } else if viewModel.loadedOnce {
                if viewModel.isWebPage {
                    webPageContent
                } else if viewModel.isFolder {
                    folderContent
                } else if viewModel.isHTTPFile {
                    httpFileContent
                } else {
                    fileContent
                }
            } else {
                welcome
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(L10n.t("Download from Link"))
        .navigationSubtitle(
            viewModel.resolvedLink == nil
                ? L10n.t("Provider is detected automatically")
                : "\(viewModel.providerDisplayName) · \(viewModel.rootName)"
        )
        .onChange(of: viewModel.currentPath) { _, _ in
            selection = []
        }
        .onChange(of: viewModel.entries) { _, entries in
            selection = selection.intersection(Set(entries.map(\.id)))
        }
        .toolbar {
            if viewModel.isFolder, viewModel.loadedOnce, viewModel.rootResource != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        downloadSelection()
                    } label: {
                        Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                    }
                    .disabled(selection.isEmpty)
                    .help(selection.isEmpty ? L10n.t("Select files or folders") : L10n.t("Download selected"))
                }
            }
        }
        .sheet(isPresented: $showingBrowser) {
            BrowserDownloadView(manager: appModel.browserManager) {
                showingBrowser = false
            }
            .environmentObject(downloads)
        }
        .alert(L10n.t("Insecure HTTP Connection"), isPresented: $showingInsecureBrowserWarning) {
            Button(L10n.t("Cancel"), role: .cancel) {
                pendingInsecureURL = nil
            }
            Button(L10n.t("Open")) {
                if let url = pendingInsecureURL {
                    startBrowser(url: url, sourcePage: url, allowInsecureHTTP: true)
                }
                pendingInsecureURL = nil
            }
        } message: {
            Text(L10n.t("This page will open without HTTPS. Enter credentials only if you trust the site. The built-in browser does not use your app cookies, passwords, or OAuth tokens."))
        }
    }

    // MARK: - Link bar

    private var linkBar: some View {
        HStack(spacing: 8) {
            TextField(L10n.t("Paste a public or direct HTTP/HTTPS link"), text: $viewModel.linkText)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await viewModel.openLink() }
                }

            Button {
                pasteFromClipboard()
            } label: {
                Label(L10n.t("Paste"), systemImage: "doc.on.clipboard")
            }
            .help(L10n.t("Paste link from clipboard"))

            Button {
                Task { await viewModel.openLink() }
            } label: {
                Text(L10n.t("Open"))
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || viewModel.isLoading
            )

            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func pasteFromClipboard() {
        guard let string = NSPasteboard.general.string(forType: .string),
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        viewModel.linkText = string
    }

    // MARK: - Welcome

    private var welcome: some View {
        ContentUnavailableView {
            Label(L10n.t("Open a Public Link"), systemImage: "link")
        } description: {
            Text(L10n.t("Paste a link to browse a file or folder.\n\nSupports Yandex Disk public links (disk.yandex.ru/d/…, yadi.sk/d/…) and direct HTTP/HTTPS file links."))
        }
    }

    // MARK: - Folder

    private var folderContent: some View {
        VStack(spacing: 0) {
            PublicBrowserHeader(
                breadcrumbs: viewModel.breadcrumbs,
                canGoBack: viewModel.canGoBack,
                isLoading: viewModel.isLoading,
                itemCount: viewModel.entries.count,
                onBack: {
                    Task { await viewModel.goBack() }
                },
                onRefresh: {
                    Task { await viewModel.refresh() }
                },
                onDownloadFolder: {
                    if let entry = viewModel.rootFolderEntry {
                        startDownload([entry])
                    }
                },
                onSelectBreadcrumb: { breadcrumb in
                    Task { await viewModel.navigate(to: breadcrumb) }
                }
            )

            Divider()

            if viewModel.entries.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("Folder is empty"), systemImage: "folder")
                } description: {
                    Text(L10n.t("There are no files or subfolders in this public folder."))
                }
            } else {
                List(selection: $selection) {
                    ForEach(viewModel.entries) { entry in
                        PublicFileRowView(
                            entry: entry,
                            onOpen: {
                                Task { await viewModel.open(entry) }
                            },
                            onDownload: {
                                downloadFromContextMenu(entry)
                            }
                        )
                        .tag(entry.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
            }
        }
    }

    // MARK: - File link

    private var fileContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let entry = viewModel.entries.first {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: FileIconProvider.icon(
                        forName: entry.name,
                        isDirectory: false,
                        mimeType: entry.mimeType
                    ))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 42, height: 42)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.name)
                            .font(.title3.weight(.semibold))
                        if let modified = entry.modified {
                            Text(modified.listDisplayString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.mimeType ?? L10n.t("Yandex Disk public file"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text(entry.displaySize)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text(L10n.t("A temporary Yandex link will be requested for download."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button {
                        startDownload([entry])
                    } label: {
                        Label(L10n.t("Download File"), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.t("File unavailable"), systemImage: "doc.questionmark")
                }
            }
        }
        .padding(24)
        .cardStyle()
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Web page

    private func openBrowser() {
        guard let link = viewModel.webPageLink else { return }
        let url = link.normalizedURL
        if url.scheme?.lowercased() == "http" {
            pendingInsecureURL = url
            showingInsecureBrowserWarning = true
        } else {
            startBrowser(url: url, sourcePage: url, allowInsecureHTTP: false)
        }
    }

    private func startBrowser(url: URL, sourcePage: URL, allowInsecureHTTP: Bool) {
        showingBrowser = true
        Task {
            await appModel.browserManager.open(
                url: url,
                sourcePage: sourcePage,
                allowInsecureHTTP: allowInsecureHTTP
            )
        }
    }

    private var webPageContent: some View {
        VStack(spacing: 18) {
            Image(systemName: "safari")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text(L10n.t("Web Page Detected"))
                    .font(.title2.weight(.semibold))
                Text(L10n.t("This is a web page. Open it in the built-in browser to download the file."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 470)
            }

            if let link = viewModel.webPageLink {
                VStack(spacing: 3) {
                    Text(link.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(link.metadata["domain"] ?? link.normalizedURL.host ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button {
                    openBrowser()
                } label: {
                    Label(L10n.t("Open Page"), systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)

                Text(L10n.t("Isolated Session"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }

            Text(L10n.t("App cookies, passwords, and OAuth tokens are not shared. HTML will not be downloaded as a file without confirmation."))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 470)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - HTTP file

    private var httpFileContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let link = viewModel.httpFileLink {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: FileIconProvider.icon(
                        forName: link.name,
                        isDirectory: false,
                        mimeType: link.metadata["contentType"]
                    ))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 42, height: 42)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(link.name)
                            .font(.title3.weight(.semibold))
                            .textSelection(.enabled)
                        Text(link.metadata["domain"] ?? link.normalizedURL.host ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text(link.size.map { FileSizeFormatter.string(for: $0) } ?? L10n.t("Unknown size"))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                    GridRow {
                        Text(L10n.t("Type"))
                            .foregroundStyle(.secondary)
                        Text(link.metadata["contentType"] ?? L10n.t("not specified"))
                            .textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.t("Domain"))
                            .foregroundStyle(.secondary)
                        Text(link.metadata["domain"] ?? link.normalizedURL.host ?? "—")
                            .textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.t("Resume"))
                            .foregroundStyle(.secondary)
                        Text(link.metadata["acceptRanges"] == "true" ? L10n.t("Supported") : L10n.t("Not supported"))
                    }
                }
                .font(.callout)

                HStack {
                    Text(L10n.t("Downloaded via aria2. The original link will be saved in history."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button {
                        startDownload(viewModel.entries)
                    } label: {
                        Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.t("File unavailable"), systemImage: "doc.questionmark")
                }
            }
        }
        .padding(24)
        .cardStyle()
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Download

    private var selectedEntries: [PublicLinkEntry] {
        viewModel.entries.filter { selection.contains($0.id) }
    }

    private func downloadSelection() {
        startDownload(selectedEntries)
    }

    private func downloadFromContextMenu(_ entry: PublicLinkEntry) {
        if selection.contains(entry.id) {
            startDownload(selectedEntries)
        } else {
            startDownload([entry])
        }
    }

    private func startDownload(_ entries: [PublicLinkEntry]) {
        guard !entries.isEmpty,
              let source = viewModel.transferSource else {
            return
        }
        let providerID = viewModel.resolvedLink?.providerID ?? .yandexDisk
        let isHTTP = providerID == .http
        let isCloudPublic = PublicLinkViewModel.cloudPublicProviders.contains(providerID)

        let panel = NSOpenPanel()
        panel.title = L10n.t("Choose Download Folder")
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
        var usedNames: Set<String> = []

        for entry in entries {
            let localName = PublicURLPolicy.uniqueLocalName(entry.name, usedNames: &usedNames)
            let destination = destinationDirectory.appendingPathComponent(
                localName,
                isDirectory: entry.isDirectory
            )
            var allowOverwrite = false

            if FileManager.default.fileExists(atPath: destination.path) {
                switch resolveConflict(for: entry, at: destination) {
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
                    accountID: (isHTTP || isCloudPublic) ? (isHTTP ? "http" : "public") : "public",
                    remoteName: "",
                    publicKey: (isHTTP || isCloudPublic) ? nil : viewModel.normalizedPublicKey,
                    providerID: providerID,
                    engineID: isHTTP ? .aria2 : (isCloudPublic ? .cloudPublic : .publicHTTP),
                    resourceType: entry.isDirectory ? .folder : .file,
                    sourcePath: (isHTTP || isCloudPublic) ? source : entry.apiPath,
                    name: entry.name,
                    isDirectory: entry.isDirectory,
                    expectedSize: entry.isDirectory ? nil : entry.size,
                    destinationURL: destination,
                    allowOverwrite: allowOverwrite,
                    metadata: (isHTTP || isCloudPublic) ? viewModel.httpMetadata : [:]
                )
            )
        }

        guard !requests.isEmpty else { return }
        downloads.enqueue(requests)
        selection = []
    }

    private enum ConflictChoice {
        case cancel
        case skip
        case replace
    }

    private func resolveConflict(for entry: PublicLinkEntry, at destination: URL) -> ConflictChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = entry.isDirectory ? L10n.t("Folder Already Exists") : L10n.t("File Already Exists")

        let partialHint = viewModel.isHTTPFile
            ? "\n\n" + L10n.t("If valid partial aria2 data exists for this URL, the download will resume.")
            : ""
        let detail = entry.isDirectory
            ? L10n.f("The folder “%@” may already contain files. “Replace” will update existing files without deleting others.", entry.name)
            : L10n.f("“%@” already exists in the selected folder. Replace it?", entry.name)
        alert.informativeText = "\(detail)\(partialHint)\n\n\(destination.path)\n\n" + L10n.t("“Cancel” will stop the entire operation.")

        alert.addButton(withTitle: L10n.t("Cancel"))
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

// MARK: - Header

private struct PublicBrowserHeader: View {
    let breadcrumbs: [PublicLinkViewModel.Breadcrumb]
    let canGoBack: Bool
    let isLoading: Bool
    let itemCount: Int
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onDownloadFolder: () -> Void
    let onSelectBreadcrumb: (PublicLinkViewModel.Breadcrumb) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(!canGoBack)
            .help(L10n.t("Back"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, breadcrumb in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }

                        if index == breadcrumbs.count - 1 {
                            Text(breadcrumb.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                        } else {
                            Button {
                                onSelectBreadcrumb(breadcrumb)
                            } label: {
                                Text(breadcrumb.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(L10n.f("Go to “%@”", breadcrumb.title))
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: 500, alignment: .leading)

            Spacer(minLength: 8)

            if isLoading && itemCount > 0 {
                ProgressView()
                    .controlSize(.small)
            }

            if itemCount > 0 && !isLoading {
                Text(ItemCountFormatter.string(itemCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Button(action: onDownloadFolder) {
                Label(L10n.t("Download Folder"), systemImage: "arrow.down.circle")
            }
            .controlSize(.small)
            .help(L10n.t("Download entire public folder"))

            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(isLoading)
            .help(L10n.t("Refresh"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - Row

private struct PublicFileRowView: View {
    let entry: PublicLinkEntry
    let onOpen: () -> Void
    let onDownload: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: FileIconProvider.icon(
                forName: entry.name,
                isDirectory: entry.isDirectory,
                mimeType: entry.mimeType
            ))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let modified = entry.modified {
                    Text(modified.listDisplayString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 24)

            if !entry.isDirectory {
                Text(entry.displaySize)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 72, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .contextMenu {
            Button {
                onDownload()
            } label: {
                Label(L10n.t("Download"), systemImage: "arrow.down.circle")
            }

            if entry.isDirectory {
                Divider()
                Button(L10n.t("Open"), action: onOpen)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.isDirectory ? L10n.f("Folder %@", entry.name) : L10n.f("File %@, %@", entry.name, entry.displaySize))
        .accessibilityHint(entry.isDirectory ? L10n.t("Double-click to open folder") : "")
        .accessibilityAction(named: Text(L10n.t("Open"))) {
            if entry.isDirectory {
                onOpen()
            }
        }
    }
}
