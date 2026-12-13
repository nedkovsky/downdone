import AppKit
import SwiftUI

struct ArchiveBrowserView: View {
    @ObservedObject var viewModel: ArchiveBrowserViewModel
    let parentBreadcrumbs: [ArchiveParentBreadcrumb]
    let onSelectParentBreadcrumb: (ArchiveParentBreadcrumb) -> Void
    let onExitArchive: () -> Void
    let onDownloadEntireArchive: () -> Void
    let onExtractEntries: ([ArchiveEntry]) -> Void
    var onPreviewEntry: ((ArchiveEntry, ArchiveIndex, RemoteFileTarget) -> Void)? = nil

    @State private var infoNotice: String?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            switch viewModel.state {
            case .idle:
                EmptyView()
            case .loading(let name, let est, let loaded):
                loadingView(name: name, estimatedSize: est, bytesLoaded: loaded)
            case .unsupported(let name, let size, let reason):
                unsupportedView(name: name, size: size, reason: reason)
            case .failed(let name, let message):
                failedView(name: name, message: message)
            case .open(let index):
                openArchiveBody(index: index)
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button {
                if !viewModel.goUp() {
                    onExitArchive()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(L10n.t("Back"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(parentBreadcrumbs) { crumb in
                        Button {
                            onSelectParentBreadcrumb(crumb)
                        } label: {
                            Text(crumb.title)
                                .font(.callout)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }

                    Button {
                        viewModel.navigateToFolder("")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.zipper")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(viewModel.archiveName)
                                .font(viewModel.archiveBreadcrumbs.isEmpty ? .callout.weight(.semibold) : .callout)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(viewModel.archiveBreadcrumbs.isEmpty ? .primary : .secondary)

                    let subparts = viewModel.archiveBreadcrumbs
                    ForEach(Array(subparts.enumerated()), id: \.offset) { idx, part in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        let targetPath = subparts[0...idx].joined(separator: "/")
                        Button {
                            viewModel.navigateToFolder(targetPath)
                        } label: {
                            Text(part)
                                .font(idx == subparts.count - 1 ? .callout.weight(.semibold) : .callout)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(idx == subparts.count - 1 ? .primary : .secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            Spacer(minLength: 8)

            if case .open = viewModel.state {
                Picker(L10n.t("Encoding"), selection: Binding(
                    get: { viewModel.selectedEncoding },
                    set: { viewModel.applyEncoding($0) }
                )) {
                    ForEach(ArchiveFilenameEncoding.allCases) { enc in
                        Text(enc.displayName).tag(enc)
                    }
                }
                .labelsHidden()
                .frame(width: 145)
                .controlSize(.small)

                Button {
                    viewModel.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(L10n.t("Refresh"))
            }

            Button {
                onDownloadEntireArchive()
            } label: {
                Label(L10n.t("Download entire archive"), systemImage: "arrow.down.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func loadingView(name: String, estimatedSize: Int64?, bytesLoaded: Int64) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(L10n.f("Reading archive catalog “%@”…", name))
                .font(.headline)
            HStack(spacing: 8) {
                if bytesLoaded > 0 {
                    Text(FileSizeFormatter.string(for: bytesLoaded))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if let estimatedSize {
                    Text(L10n.f("Archive size: %@", FileSizeFormatter.string(for: estimatedSize)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Button(L10n.t("Cancel"), role: .cancel) {
                    viewModel.cancelOpen()
                    onExitArchive()
                }
                .buttonStyle(.bordered)
                Button(L10n.t("Download entire archive")) {
                    viewModel.cancelOpen()
                    onExitArchive()
                    onDownloadEntireArchive()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func unsupportedView(name: String, size: Int64?, reason: String) -> some View {
        ContentUnavailableView {
            Label(L10n.t("Selective archive reading unavailable"), systemImage: "doc.zipper")
        } description: {
            VStack(spacing: 8) {
                if let size {
                    Text(L10n.f("This storage does not support selective archive reads. To continue, download the entire archive “%@” — %@.", name, FileSizeFormatter.string(for: size)))
                } else {
                    Text(L10n.f("This storage does not support selective archive reads for “%@”.", name))
                }
                if !reason.isEmpty {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } actions: {
            Button(L10n.t("Cancel")) {
                onExitArchive()
            }
            Button(L10n.t("Download entire archive")) {
                onExitArchive()
                onDownloadEntireArchive()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func failedView(name: String, message: String) -> some View {
        ContentUnavailableView {
            Label(L10n.t("Could not open archive"), systemImage: "exclamationmark.triangle")
        } description: {
            Text("\(name)\n\(message)")
                .textSelection(.enabled)
        } actions: {
            Button(L10n.t("Back")) {
                onExitArchive()
            }
            Button(L10n.t("Retry")) {
                viewModel.refresh()
            }
            Button(L10n.t("Download entire archive")) {
                onExitArchive()
                onDownloadEntireArchive()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func openArchiveBody(index: ArchiveIndex) -> some View {
        let entries = viewModel.visibleEntries
        let summary = viewModel.selectionSummary

        return VStack(spacing: 0) {
            // Filter, sort & quick selection controls
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField(L10n.t("Search archive catalog"), text: $viewModel.searchQuery)
                        .textFieldStyle(.plain)
                    if !viewModel.searchQuery.isEmpty {
                        Button {
                            viewModel.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1))
                )
                .frame(maxWidth: 280)

                Picker(L10n.t("Sort"), selection: $viewModel.sortField) {
                    ForEach(ArchiveSortField.allCases) { field in
                        Text(field.title).tag(field)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
                .controlSize(.small)

                Button {
                    viewModel.sortAscending.toggle()
                } label: {
                    Image(systemName: viewModel.sortAscending ? "arrow.up" : "arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(L10n.t("Select All")) {
                    viewModel.selectAllVisible()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(entries.isEmpty)

                Button(L10n.t("Clear Selection")) {
                    viewModel.clearSelection()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(viewModel.selectedIDs.isEmpty)

                if let onPreviewEntry, let previewCandidate = previewableSelection(in: entries) {
                    Button {
                        if let target = viewModel.target {
                            onPreviewEntry(previewCandidate, index, target)
                        }
                    } label: {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.t("Preview"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if let infoNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color.accentColor)
                    Text(infoNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        self.infoNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }

            Divider()

            if entries.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("No matching archive entries"), systemImage: "doc.zipper")
                } description: {
                    Text(viewModel.searchQuery.isEmpty
                        ? L10n.t("This folder inside the archive is empty.")
                        : L10n.t("Try a different search query."))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $viewModel.selectedIDs) {
                    ForEach(entries) { entry in
                        archiveRow(entry: entry, index: index, showFullPath: !viewModel.searchQuery.isEmpty)
                            .tag(entry.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
            }

            Divider()

            // Bottom selection summary & extraction actions
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.f(
                            "Selected %lld of %lld files",
                            Int64(summary.selectedFileCount),
                            Int64(summary.totalFileCount)
                        )
                    )
                    .font(.callout.weight(.medium))
                    .monospacedDigit()

                    HStack(spacing: 6) {
                        Text(
                            L10n.f(
                                "To download %@ · After extraction %@",
                                FileSizeFormatter.string(for: Int64(summary.compressedBytes)),
                                FileSizeFormatter.string(for: Int64(summary.uncompressedBytes))
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                        if index.isZip64 {
                            Text("ZIP64")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                .foregroundStyle(Color.accentColor)
                        }
                        if viewModel.loadedFromCache {
                            Text(L10n.t("Cached catalog"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Spacer()

                Button(L10n.t("Extract all")) {
                    onExtractEntries(viewModel.allEntriesForExtraction())
                }
                .buttonStyle(.bordered)
                .disabled(index.entries.isEmpty)

                Button {
                    let chosen = viewModel.selectedEntriesForExtraction()
                    onExtractEntries(chosen)
                } label: {
                    Label(L10n.t("Extract selected"), systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.selectedIDs.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    private func archiveRow(entry: ArchiveEntry, index: ArchiveIndex, showFullPath: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: iconName(for: entry))
                .font(.system(size: 16))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : (entry.unsupportedReason != nil ? Color.orange : Color.secondary))
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name.isEmpty ? entry.path : entry.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let reason = entry.unsupportedReason {
                        Text(reason)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.15)))
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 8) {
                    if showFullPath && !entry.parentPath.isEmpty {
                        Text(entry.parentPath)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Text(ArchiveBrowserViewModel.typeLabel(for: entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let modified = entry.modified {
                        Text(modified.listDisplayString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 16)

            if !entry.isDirectory {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(FileSizeFormatter.string(for: Int64(entry.uncompressedSize)))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text(L10n.f("in archive %@", FileSizeFormatter.string(for: Int64(entry.compressedSize))))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 110, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if entry.isDirectory {
                viewModel.openFolder(entry)
            } else if let onPreviewEntry,
                      PreviewFormat.isSupported(fileName: entry.name),
                      let target = viewModel.target {
                onPreviewEntry(entry, index, target)
            }
        }
        .contextMenu {
            if entry.isDirectory {
                Button(L10n.t("Open")) {
                    viewModel.openFolder(entry)
                }
                Button(L10n.t("Extract folder")) {
                    onExtractEntries(viewModel.folderEntriesForExtraction(entry))
                }
            } else {
                if let onPreviewEntry,
                   PreviewFormat.isSupported(fileName: entry.name),
                   let target = viewModel.target {
                    Button {
                        onPreviewEntry(entry, index, target)
                    } label: {
                        Label(L10n.t("Preview"), systemImage: "eye")
                    }
                    Divider()
                }
                Button(L10n.t("Extract selected")) {
                    if viewModel.selectedIDs.contains(entry.id) {
                        onExtractEntries(viewModel.selectedEntriesForExtraction())
                    } else {
                        onExtractEntries([entry])
                    }
                }
                .disabled(entry.unsupportedReason != nil && viewModel.selectedIDs.isEmpty)
            }
            Divider()
            Button(L10n.t("Extract all")) {
                onExtractEntries(viewModel.allEntriesForExtraction())
            }
            Button(L10n.t("Download entire archive")) {
                onDownloadEntireArchive()
            }
        }
    }

    private func previewableSelection(in entries: [ArchiveEntry]) -> ArchiveEntry? {
        entries.first {
            viewModel.selectedIDs.contains($0.id)
                && !$0.isDirectory
                && PreviewFormat.isSupported(fileName: $0.name)
        }
    }

    private func iconName(for entry: ArchiveEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        if entry.isSymlink { return "link" }
        if entry.isEncrypted { return "lock.fill" }
        if let fmt = PreviewFormat.from(fileName: entry.name) {
            return fmt == .pdf ? "doc.richtext" : "photo"
        }
        return "doc"
    }
}

@MainActor
enum ArchiveExtractionUI {
    static func enqueueExtraction(
        entries: [ArchiveEntry],
        viewModel: ArchiveBrowserViewModel,
        accountID: String,
        remoteName: String,
        providerID: ProviderID,
        archivePath: String,
        archiveParentPath: String,
        downloads: DownloadManager
    ) {
        let extractable = entries.filter { $0.isDirectory || $0.unsupportedReason == nil }
        let fileEntries = extractable.filter { !$0.isDirectory }
        guard !fileEntries.isEmpty || !extractable.isEmpty else { return }
        guard case .open(let index) = viewModel.state,
              let target = viewModel.target else { return }

        let panel = NSOpenPanel()
        panel.title = L10n.t("Extraction destination")
        panel.message = L10n.t("Choose a folder to extract the selected archive items.")
        panel.prompt = L10n.t("Extract")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        if let downloadsDirectory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloadsDirectory
        }
        guard panel.runModal() == .OK, let baseDirectory = panel.url else { return }

        let folderStem = (index.archiveName as NSString).deletingPathExtension
        let destinationRoot = baseDirectory.appendingPathComponent(
            folderStem.isEmpty ? index.archiveName : folderStem,
            isDirectory: true
        )

        let resolvedBase = baseDirectory.resolvingSymlinksInPath()
        let external = ExternalDownloadDestination.capture(
            target: resolvedBase.appendingPathComponent(destinationRoot.lastPathComponent, isDirectory: true),
            disks: LocalStorage.mountedDisks()
        )
        if let external, external.uuid == nil {
            let alert = NSAlert()
            alert.messageText = ExternalDestinationError.unidentified.localizedDescription
            alert.runModal()
            return
        }

        let compressedTotal = fileEntries.reduce(UInt64(0)) { $0 &+ $1.compressedSize }
        let uncompressedTotal = fileEntries.reduce(UInt64(0)) { $0 &+ $1.uncompressedSize }
        let requiredBytes = uncompressedTotal > 0 ? uncompressedTotal &+ ArchiveExtractionDownloadEngine.tempHeadroomBytes : 0
        if requiredBytes > 0, let available = ArchiveExtractionDownloadEngine.systemAvailableSpace(at: baseDirectory) {
            if available < 0 || UInt64(available) < requiredBytes {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L10n.t("Not enough free disk space")
                alert.informativeText = L10n.f(
                    "Need %@, available %@.",
                    FileSizeFormatter.string(for: Int64(min(requiredBytes, UInt64(Int64.max)))),
                    FileSizeFormatter.string(for: available)
                )
                alert.runModal()
                return
            }
        }

        var allowOverwrite = false
        let existingConflicts = fileEntries.filter { entry in
            let comps = entry.path.split(separator: "/").map(String.init)
            let dest = comps.reduce(destinationRoot) { $0.appendingPathComponent($1, isDirectory: false) }
            return FileManager.default.fileExists(atPath: dest.path)
        }
        if !existingConflicts.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.t("Files already exist")
            alert.informativeText = L10n.f(
                "%lld selected files already exist in “%@”. Replace them or skip existing matching files?",
                Int64(existingConflicts.count),
                destinationRoot.lastPathComponent
            )
            alert.addButton(withTitle: L10n.t("Cancel"))
            alert.addButton(withTitle: L10n.t("Skip Existing"))
            let replaceBtn = alert.addButton(withTitle: L10n.t("Replace"))
            replaceBtn.hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                return
            case .alertSecondButtonReturn:
                allowOverwrite = false
            default:
                allowOverwrite = true
            }
        }

        do {
            let plan = try ArchiveExtractionPlan.make(
                index: index,
                entries: extractable,
                target: target,
                archiveParentPath: archiveParentPath,
                allowOverwrite: allowOverwrite
            )
            let displayName = fileEntries.count == 1
                ? "\(index.archiveName) → \(fileEntries[0].name)"
                : L10n.f("%@ (%lld items)", index.archiveName, Int64(fileEntries.count))
            let request = DownloadRequest(
                accountID: accountID,
                remoteName: remoteName,
                providerID: providerID,
                engineID: .archiveExtract,
                resourceType: .folder,
                sourcePath: archivePath,
                name: displayName,
                isDirectory: true,
                expectedSize: Int64(min(compressedTotal, UInt64(Int64.max))),
                destinationURL: destinationRoot,
                allowOverwrite: allowOverwrite,
                externalDestination: external,
                archivePlan: plan
            )
            downloads.enqueue([request])
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.t("Archive Extraction")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
