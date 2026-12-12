import SwiftUI

struct LocalFilesView: View {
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

    var body: some View {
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
        .task(id: refreshID) { await load(location: location) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in refresh() }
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
        List(entries) { item in
            Button {
                guard let location, validateOpen(location) else { return }
                if item.isDirectory {
                    browse(Location(folder: item.url, root: location.root, disk: location.disk))
                } else {
                    NSWorkspace.shared.open(item.url)
                }
            } label: {
                HStack {
                    Label(item.name, systemImage: item.isDirectory ? "folder" : "doc")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if let size = item.size {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .listStyle(.inset)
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
        self.location = location
        refresh()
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
