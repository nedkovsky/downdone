import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SharedSpacesView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var spacesManager: SharedSpacesManager

    @State private var showCreateSheet = false
    @State private var newTitle = ""
    @State private var newMode: SpaceMode = .folder
    @State private var currentFolderId: String? = nil
    @State private var searchQuery = ""
    @State private var sortOrder: SharedSpaceSortOrder = .name
    @State private var sortAscending = true
    @State private var copiedInvite = false
    @State private var statusBanner: String?

    private var palette: BentoPalette { BentoPalette(colorScheme: colorScheme) }

    private var activeDocument: SharedSpaceDocument? {
        spacesManager.spaces.first(where: { $0.space.spaceId == spacesManager.selectedSpaceId })
            ?? spacesManager.spaces.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            spacesHeaderBar

            if let err = spacesManager.lastError {
                bannerView(text: err, isError: true) {
                    spacesManager.lastError = nil
                }
            }
            if let banner = statusBanner {
                bannerView(text: banner, isError: false) {
                    statusBanner = nil
                }
            }

            if spacesManager.spaces.isEmpty {
                emptyStateCard
            } else if let doc = activeDocument {
                spaceDetailCard(doc: doc)
            }
        }
        .onAppear {
            spacesManager.reloadFromStore()
        }
        .sheet(isPresented: $showCreateSheet) {
            createSpaceSheet
        }
    }

    private var spacesHeaderBar: some View {
        HStack(spacing: 10) {
            if !spacesManager.spaces.isEmpty {
                Picker(L10n.t("Space"), selection: Binding(
                    get: { spacesManager.selectedSpaceId ?? spacesManager.spaces.first?.space.spaceId ?? "" },
                    set: { next in
                        spacesManager.selectedSpaceId = next
                        currentFolderId = nil
                        spacesManager.refreshLocalBindingsHealth(spaceId: next)
                    }
                )) {
                    ForEach(spacesManager.spaces, id: \.space.spaceId) { doc in
                        Text(doc.space.title).tag(doc.space.spaceId)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280)
            }

            Spacer()

            Button {
                newTitle = ""
                newMode = .folder
                showCreateSheet = true
            } label: {
                Label(L10n.t("New Space"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(cardBackground)
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.t("Shared Spaces"), systemImage: "folder.badge.person.crop")
                .font(.headline)
            Text(spacesManager.organizerNoticeText)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                newTitle = ""
                newMode = .folder
                showCreateSheet = true
            } label: {
                Label(L10n.t("Create Shared Space"), systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    private func spaceDetailCard(doc: SharedSpaceDocument) -> some View {
        let items = spacesManager.sortedFilteredItems(
            spaceId: doc.space.spaceId,
            parentFolderId: currentFolderId,
            searchQuery: searchQuery,
            sortOrder: sortOrder,
            ascending: sortAscending
        )
        let membersById = Dictionary(uniqueKeysWithValues: doc.members.map { ($0.deviceId, $0) })

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(doc.space.title)
                        .font(.headline)
                    Text(spaceSubtitle(for: doc.space))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker(L10n.t("View"), selection: Binding(
                    get: { doc.space.preferredView },
                    set: { view in
                        try? spacesManager.setPreferredView(spaceId: doc.space.spaceId, view: view)
                    }
                )) {
                    Text(L10n.t("List")).tag(SpaceViewMode.list)
                    Text(L10n.t("Board")).tag(SpaceViewMode.board)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }

            HStack(spacing: 8) {
                Button {
                    pickLocalURLs(spaceId: doc.space.spaceId, directories: false)
                } label: {
                    Label(L10n.t("Add Files"), systemImage: "doc.badge.plus")
                }

                Button {
                    pickLocalURLs(spaceId: doc.space.spaceId, directories: true)
                } label: {
                    Label(L10n.t("Add Folder"), systemImage: "folder.badge.plus")
                }

                Button {
                    spacesManager.refreshLocalBindingsHealth(spaceId: doc.space.spaceId)
                } label: {
                    Label(L10n.t("Recheck Files"), systemImage: "arrow.clockwise")
                }

                Spacer()

                if let link = spacesManager.activeInviteLinks[doc.space.spaceId] {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.shareableURL.absoluteString, forType: .string)
                        copiedInvite = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedInvite = false
                        }
                    } label: {
                        Label(
                            copiedInvite ? L10n.t("Copied") : L10n.t("Copy Invite Link"),
                            systemImage: copiedInvite ? "checkmark" : "link"
                        )
                    }
                }

                Button {
                    _ = try? spacesManager.rotateInvite(spaceId: doc.space.spaceId)
                    statusBanner = L10n.t("Previous invite revoked and new invite created.")
                } label: {
                    Label(L10n.t("Rotate Invite"), systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            HStack(spacing: 8) {
                if currentFolderId != nil {
                    Button {
                        currentFolderId = parentOf(folderId: currentFolderId, in: doc.items)
                    } label: {
                        Label(L10n.t("Back"), systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                TextField(L10n.t("Filter files and items"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)

                Picker(L10n.t("Sort"), selection: $sortOrder) {
                    Text(L10n.t("Name")).tag(SharedSpaceSortOrder.name)
                    Text(L10n.t("Size")).tag(SharedSpaceSortOrder.size)
                    Text(L10n.t("Updated")).tag(SharedSpaceSortOrder.updatedAt)
                    Text(L10n.t("Owner")).tag(SharedSpaceSortOrder.owner)
                }
                .labelsHidden()
                .frame(width: 110)
            }

            if items.isEmpty {
                Text(L10n.t("No published files yet. Added files stay on your disk until downloaded."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ForEach(items, id: \.itemId) { item in
                    spaceItemRow(item: item, doc: doc, membersById: membersById)
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private func spaceItemRow(
        item: SpaceItem,
        doc: SharedSpaceDocument,
        membersById: [String: SpaceDeviceMember]
    ) -> some View {
        let availability = spacesManager.effectiveAvailability(for: item, in: doc)
        let ownerName = membersById[item.authorDeviceId]?.displayName ?? item.authorDeviceId

        return HStack(spacing: 10) {
            Image(systemName: iconName(for: item.kind))
                .foregroundStyle(.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if item.kind == .file || item.kind == .reference {
                        Text(availabilityLabel(availability))
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(availabilityColor(availability).opacity(0.16), in: Capsule())
                            .foregroundStyle(availabilityColor(availability))
                    }
                }
                HStack(spacing: 8) {
                    Text(ownerName)
                    if let file = item.file {
                        Text(FileSizeFormatter.string(for: Int64(min(file.sizeBytes, UInt64(Int64.max)))))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if item.kind == .folder {
                Button(L10n.t("Open")) {
                    currentFolderId = item.itemId
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if availability == .fileMoved || availability == .volumeDisconnected {
                Button(L10n.t("Relink")) {
                    pickRelinkFile(spaceId: doc.space.spaceId, itemId: item.itemId)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Button(role: .destructive) {
                try? spacesManager.unpublishItem(spaceId: doc.space.spaceId, itemId: item.itemId)
            } label: {
                Image(systemName: "eye.slash")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("Unpublish"))
        }
        .padding(.vertical, 6)
    }

    private var createSpaceSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("Create Shared Space"))
                .font(.headline)

            TextField(L10n.t("Space title"), text: $newTitle)
                .textFieldStyle(.roundedBorder)

            Picker(L10n.t("Mode"), selection: $newMode) {
                Text(L10n.t("Shared Folder (Persistent)")).tag(SpaceMode.folder)
                Text(L10n.t("Workstation Board (24h)")).tag(SpaceMode.board)
            }
            .pickerStyle(.radioGroup)

            Text(spacesManager.organizerNoticeText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(L10n.t("Cancel")) {
                    showCreateSheet = false
                }
                Button(L10n.t("Create")) {
                    _ = try? spacesManager.createSpace(title: newTitle, mode: newMode)
                    showCreateSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func pickLocalURLs(spaceId: String, directories: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        do {
            let report = try spacesManager.publishLocalURLs(
                spaceId: spaceId,
                urls: panel.urls,
                parentFolderId: currentFolderId
            )
            if !report.skippedPaths.isEmpty {
                statusBanner = L10n.f("Published with %lld skipped items.", Int64(report.skippedPaths.count))
            }
        } catch {
            spacesManager.lastError = error.localizedDescription
        }
    }

    private func pickRelinkFile(spaceId: String, itemId: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try spacesManager.relinkItem(spaceId: spaceId, itemId: itemId, candidateURL: url)
            switch result {
            case .restored:
                statusBanner = L10n.t("File binding restored.")
            case .differentContent:
                statusBanner = L10n.t("Selected file has different content; confirm publishing a new version.")
            }
        } catch {
            spacesManager.lastError = error.localizedDescription
        }
    }

    private func parentOf(folderId: String?, in items: [SpaceItem]) -> String? {
        guard let folderId else { return nil }
        return items.first(where: { $0.itemId == folderId })?.parentFolderId
    }

    private func spaceSubtitle(for space: SharedSpace) -> String {
        let modeText = space.mode == .folder ? L10n.t("Persistent Folder") : L10n.t("Temporary Board")
        let stateText: String
        switch space.state {
        case .active: stateText = L10n.t("Active")
        case .expired: stateText = L10n.t("Expired")
        case .closed: stateText = L10n.t("Closed")
        }
        return "\(modeText) · \(stateText)"
    }

    private func iconName(for kind: SpaceItemKind) -> String {
        switch kind {
        case .folder: "folder.fill"
        case .file: "doc"
        case .note: "note.text"
        case .link: "link"
        case .reference: "photo"
        }
    }

    private func availabilityLabel(_ availability: SpaceFileAvailability) -> String {
        switch availability {
        case .available: L10n.t("Available")
        case .ownerOffline: L10n.t("Owner offline")
        case .organizerOffline: L10n.t("Organizer offline")
        case .volumeDisconnected: L10n.t("Connect drive")
        case .fileMoved: L10n.t("File moved")
        case .versionChanged: L10n.t("Version changed")
        case .accessDenied: L10n.t("Access denied")
        case .unpublished: L10n.t("Unpublished")
        }
    }

    private func availabilityColor(_ availability: SpaceFileAvailability) -> Color {
        switch availability {
        case .available: .green
        case .ownerOffline, .organizerOffline: .secondary
        case .volumeDisconnected, .fileMoved, .versionChanged: .orange
        case .accessDenied, .unpublished: .red
        }
    }

    private func bannerView(text: String, isError: Bool, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .orange : Color.accentColor)
            Text(text).font(.callout)
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(colorScheme == .dark ? Color(white: 0.135) : palette.card)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: 1)
            )
    }
}
