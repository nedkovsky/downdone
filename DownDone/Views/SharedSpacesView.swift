import AppKit
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
struct SharedSpacesView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var spacesManager: SharedSpacesManager

    @State private var showCreateSheet = false
    @State private var showNoteSheet = false
    @State private var showLinkSheet = false
    @State private var editingNoteItem: SpaceItem? = nil
    @State private var noteTitle = ""
    @State private var noteBody = ""
    @State private var linkTitle = ""
    @State private var linkURLText = ""
    @State private var boardZoom: CGFloat = 1.0
    @State private var boardPan: CGSize = .zero
    @State private var liveDragOffsets: [String: CGSize] = [:]
    @State private var newTitle = ""
    @State private var newMode: SpaceMode = .folder
    @State private var currentFolderId: String? = nil
    @State private var searchQuery = ""
    @State private var sortOrder: SharedSpaceSortOrder = .name
    @State private var sortAscending = true
    @State private var copiedInvite = false
    @State private var showInviteQR = false
    @State private var manualApproval = false
    @State private var hostBusy = false
    @State private var organizerName = Host.current().localizedName ?? "Mac"
    @State private var deleteId: String?
    @State private var statusBanner: String?
    @State private var showSaveSpaceConfirm = false
    @State private var showCloseSpaceConfirm = false
    @State private var showParticipants = false

    private var palette: BentoPalette { BentoPalette(colorScheme: colorScheme) }

    private var activeDocument: SharedSpaceDocument? {
        spacesManager.spaces.first(where: { $0.space.spaceId == spacesManager.selectedSpaceId })
            ?? spacesManager.spaces.first
    }

    private func performHostAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !hostBusy else { return }
        hostBusy = true
        spacesManager.lastError = nil
        statusBanner = nil
        Task { @MainActor in
            defer { hostBusy = false }
            do { try await action() }
            catch { spacesManager.lastError = L10n.t("Failed") }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            spacesHeaderBar

            if hostBusy {
                ProgressView().controlSize(.small)
            }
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
        .disabled(hostBusy)
        .onAppear {
            spacesManager.reloadFromStore()
        }
        .sheet(isPresented: $showCreateSheet) {
            createSpaceSheet
        }
        .sheet(isPresented: $showNoteSheet) {
            createNoteSheet
        }
        .sheet(isPresented: $showLinkSheet) {
            createLinkSheet
        }
        .alert(L10n.t("Save Shared Space"), isPresented: $showSaveSpaceConfirm) {
            Button(L10n.t("Cancel"), role: .cancel) {}
            Button(L10n.t("Save Space")) {
                guard let spaceId = activeDocument?.space.spaceId else { return }
                performHostAction {
                    try await spacesManager.changeHostedSpace(.save, spaceId: spaceId)
                    statusBanner = L10n.t("Space saved as a persistent Shared Folder. Temporary invites and browser guests were dropped.")
                }
            }
        } message: {
            Text(L10n.t("Converts this temporary board into a persistent Shared Folder, drops temporary invites and guest sessions, and keeps approved permanent members."))
        }
        .alert(L10n.t("Remove") + " · " + L10n.t("Close Space for All?"), isPresented: $showCloseSpaceConfirm) {
            Button(L10n.t("Cancel"), role: .cancel) { deleteId = nil }
            Button(L10n.t("Close for All") + " · " + L10n.t("Remove"), role: .destructive) {
                guard let id = deleteId else { return }
                deleteId = nil
                performHostAction {
                    try await spacesManager.changeHostedSpace(.delete, spaceId: id)
                    statusBanner = L10n.t("Space closed for all participants. Your local original files and downloads were not modified.")
                }
            }
        } message: {
            Text(L10n.t("All invite links and shared catalog access will stop immediately. Your original files, downloads, and Quick Notes remain untouched."))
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
                manualApproval = false
                spacesManager.lastError = nil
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
                manualApproval = false
                spacesManager.lastError = nil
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

            BentoFlowLayout(spacing: 8) {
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
                    editingNoteItem = nil
                    noteTitle = ""
                    noteBody = ""
                    showNoteSheet = true
                } label: {
                    Label(L10n.t("Add Note"), systemImage: "note.text.badge.plus")
                }

                Button {
                    linkTitle = ""
                    linkURLText = "https://"
                    showLinkSheet = true
                } label: {
                    Label(L10n.t("Add Link"), systemImage: "link.badge.plus")
                }

                Button {
                    spacesManager.refreshLocalBindingsHealth(spaceId: doc.space.spaceId)
                } label: {
                    Label(L10n.t("Recheck Files"), systemImage: "arrow.clockwise")
                }

            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(doc.space.state != .active)

            hostControls(doc)

            if showParticipants {
                participantsSection(doc: doc)
            }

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
            } else if doc.space.preferredView == .board {
                boardCanvasSection(doc: doc, items: items, membersById: membersById)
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
                    if let note = item.noteText, !note.isEmpty {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if let rawLink = item.linkURL,
                              let safeURL = try? SharedSpaceValidator.validateLinkURL(rawLink) {
                        Button(safeURL.absoluteString) {
                            NSWorkspace.shared.open(safeURL)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .lineLimit(1)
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

                if item.kind == .note {
                    Button(L10n.t("Edit")) {
                        editingNoteItem = item
                        noteTitle = item.title
                        noteBody = item.noteText ?? ""
                        showNoteSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if item.kind == .folder {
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

            TextField(L10n.t("Name"), text: $organizerName)
                .textFieldStyle(.roundedBorder)
            TextField(L10n.t("Space title"), text: $newTitle)
                .textFieldStyle(.roundedBorder)

            Picker(L10n.t("Mode"), selection: $newMode) {
                Text(L10n.t("Shared Folder (Persistent)")).tag(SpaceMode.folder)
                Text(L10n.t("Workstation Board (24h)")).tag(SpaceMode.board)
            }
            .pickerStyle(.radioGroup)

            Toggle(approvalLabel, isOn: $manualApproval)
            if hostBusy { ProgressView().controlSize(.small) }
            if let error = spacesManager.lastError { Text(error).foregroundStyle(.orange) }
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
                    performHostAction {
                        _ = try await spacesManager.createHostedSpace(title: newTitle, organizerName: organizerName,
                            temporary: newMode == .board, manualApproval: manualApproval)
                        currentFolderId = nil
                        showCreateSheet = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled((try? SharedSpaceValidator.validateTitle(newTitle)) == nil ||
                          (try? SharedSpaceValidator.validateDeviceName(organizerName)) == nil)
            }
        }
        .disabled(hostBusy)
        .interactiveDismissDisabled(hostBusy)
        .padding(20)
        .frame(width: 420)
    }

    private func boardCanvasSection(
        doc: SharedSpaceDocument,
        items: [SpaceItem],
        membersById: [String: SpaceDeviceMember]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    boardZoom = max(0.35, boardZoom - 0.15)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                Text("\(Int((boardZoom * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .frame(width: 44)
                Button {
                    boardZoom = min(2.2, boardZoom + 0.15)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                Button(L10n.t("Show All")) {
                    fitBoardViewport(items: items, width: 760, height: 380)
                }
                Spacer()
                Text(L10n.t("Drag cards to arrange"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.22) : Color.secondary.opacity(0.06))

                    ForEach(Array(items.enumerated()), id: \.element.itemId) { idx, item in
                        let basePos = item.boardPosition ?? SharedSpacesManager.defaultBoardPosition(existingCount: idx)
                        let drag = liveDragOffsets[item.itemId] ?? .zero
                        let scaledX = (basePos.x * boardZoom) + boardPan.width + drag.width
                        let scaledY = (basePos.y * boardZoom) + boardPan.height + drag.height

                        boardCardView(
                            item: item,
                            doc: doc,
                            membersById: membersById,
                            width: max(180, basePos.width * boardZoom),
                            minHeight: max(110, basePos.height * boardZoom)
                        )
                        .offset(x: scaledX, y: scaledY)
                        .zIndex(Double(basePos.zIndex))
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    liveDragOffsets[item.itemId] = value.translation
                                }
                                .onEnded { value in
                                    liveDragOffsets.removeValue(forKey: item.itemId)
                                    let nextPos = SpaceBoardPosition(
                                        x: basePos.x + (value.translation.width / max(0.25, boardZoom)),
                                        y: basePos.y + (value.translation.height / max(0.25, boardZoom)),
                                        width: basePos.width,
                                        height: basePos.height,
                                        zIndex: basePos.zIndex
                                    )
                                    do {
                                        try spacesManager.moveItemOnBoard(
                                            spaceId: doc.space.spaceId,
                                            itemId: item.itemId,
                                            position: nextPos
                                        )
                                    } catch {
                                        spacesManager.lastError = error.localizedDescription
                                    }
                                }
                        )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .frame(minHeight: 380, maxHeight: 480)
        }
    }

    private func boardCardView(
        item: SpaceItem,
        doc: SharedSpaceDocument,
        membersById: [String: SpaceDeviceMember],
        width: CGFloat,
        minHeight: CGFloat
    ) -> some View {
        let availability = spacesManager.effectiveAvailability(for: item, in: doc)
        let ownerName = membersById[item.authorDeviceId]?.displayName ?? item.authorDeviceId

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: iconName(for: item.kind))
                    .foregroundStyle(.secondary)
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }

            if let note = item.noteText {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            } else if let rawURL = item.linkURL,
                      let safeURL = try? SharedSpaceValidator.validateLinkURL(rawURL) {
                Button(safeURL.absoluteString) {
                    NSWorkspace.shared.open(safeURL)
                }
                .buttonStyle(.link)
                .font(.caption)
                .lineLimit(2)
            } else if let file = item.file {
                Text(FileSizeFormatter.string(for: Int64(min(file.sizeBytes, UInt64(Int64.max)))))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Text(ownerName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if item.kind == .file || item.kind == .reference {
                    Text(availabilityLabel(availability))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(availabilityColor(availability))
                }
                if item.kind == .note {
                    Button(L10n.t("Edit")) {
                        editingNoteItem = item
                        noteTitle = item.title
                        noteBody = item.noteText ?? ""
                        showNoteSheet = true
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }
        }
        .padding(10)
        .frame(width: width, alignment: .topLeading)
        .frame(minHeight: minHeight, alignment: .topLeading)
        .background(cardBackground)
    }

    private func fitBoardViewport(items: [SpaceItem], width: CGFloat, height: CGFloat) {
        guard let bounds = SharedSpacesManager.computeBoardBounds(items: items) else {
            boardZoom = 1.0
            boardPan = .zero
            return
        }
        let padding: CGFloat = 24
        let contentW = max(120, CGFloat(bounds.maxX - bounds.minX))
        let contentH = max(120, CGFloat(bounds.maxY - bounds.minY))
        let fitScale = min((width - padding * 2) / contentW, (height - padding * 2) / contentH)
        let clampedZoom = max(0.35, min(1.5, fitScale))
        boardZoom = clampedZoom
        boardPan = CGSize(
            width: padding - CGFloat(bounds.minX) * clampedZoom,
            height: padding - CGFloat(bounds.minY) * clampedZoom
        )
    }

    private var createNoteSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editingNoteItem == nil ? L10n.t("New Space Note") : L10n.t("Edit Space Note"))
                .font(.headline)
            Text(L10n.t("Space notes live inside this Shared Space and are separate from Quick Notes."))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(L10n.t("Title"), text: $noteTitle)
                .textFieldStyle(.roundedBorder)
                .disabled(editingNoteItem != nil)
            TextEditor(text: $noteBody)
                .font(.body)
                .frame(height: 150)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line, lineWidth: 1))
            HStack {
                Spacer()
                Button(L10n.t("Cancel")) { showNoteSheet = false }
                Button(L10n.t("Save")) {
                    guard let spaceId = activeDocument?.space.spaceId else { return }
                    do {
                        if let existing = editingNoteItem {
                            try spacesManager.updateNote(spaceId: spaceId, itemId: existing.itemId, noteText: noteBody)
                        } else {
                            _ = try spacesManager.createNote(
                                spaceId: spaceId,
                                title: noteTitle,
                                noteText: noteBody,
                                parentFolderId: currentFolderId
                            )
                        }
                        showNoteSheet = false
                    } catch {
                        spacesManager.lastError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(noteTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var createLinkSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("Add Link to Space"))
                .font(.headline)
            TextField(L10n.t("Title (optional)"), text: $linkTitle)
                .textFieldStyle(.roundedBorder)
            TextField("https://example.com", text: $linkURLText)
                .textFieldStyle(.roundedBorder)
            Text(L10n.t("Only http:// and https:// links are allowed."))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L10n.t("Cancel")) { showLinkSheet = false }
                Button(L10n.t("Add")) {
                    guard let spaceId = activeDocument?.space.spaceId else { return }
                    do {
                        _ = try spacesManager.createLink(
                            spaceId: spaceId,
                            title: linkTitle,
                            urlString: linkURLText,
                            parentFolderId: currentFolderId
                        )
                        showLinkSheet = false
                    } catch {
                        spacesManager.lastError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(linkURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
        case .active: stateText = spacesManager.hostedInvite(spaceId: space.spaceId) == nil ? L10n.t("Organizer offline") : L10n.t("Active")
        case .expired: stateText = L10n.t("Expired")
        case .paused: stateText = L10n.t("Paused")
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

    private var approvalLabel: String {
        L10n.t("Participants") + " · " + L10n.t("Manual only")
    }

    private func hostControls(_ doc: SharedSpaceDocument) -> some View {
        let id = doc.space.spaceId
        let live = spacesManager.hostedInvite(spaceId: id)
        let count = spacesManager.waitingGuests[id]?.count ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            BentoFlowLayout(spacing: 8) {
                if doc.space.state == .active, let link = live {
                    Button { showInviteQR.toggle() } label: {
                        Label("PIN / QR", systemImage: "qrcode")
                    }
                    .popover(isPresented: $showInviteQR) {
                        SpaceInvitePopover(link: link)
                            .environmentObject(spacesManager)
                            .id(link.inviteId)
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.shareableURL.absoluteString, forType: .string)
                        copiedInvite = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedInvite = false }
                    } label: {
                        Label(copiedInvite ? L10n.t("Copied") : L10n.t("Copy Invite Link"),
                              systemImage: copiedInvite ? "checkmark" : "link")
                    }
                    Button(L10n.t("Rotate Invite")) {
                        performHostAction {
                            try await spacesManager.rotateHostedInvite(spaceId: id)
                            statusBanner = L10n.t("Previous invite revoked and new invite created.")
                        }
                    }
                    Button(L10n.t("Pause")) {
                        performHostAction { try await spacesManager.changeHostedSpace(.pause, spaceId: id) }
                    }
                } else if doc.space.state == .active || doc.space.state == .paused {
                    Button(L10n.t("Resume")) {
                        performHostAction { try await spacesManager.changeHostedSpace(.reopen, spaceId: id) }
                    }
                }
                Button {
                    showParticipants.toggle()
                } label: {
                    Label(count > 0 ? L10n.f("Participants (%lld pending)", Int64(count)) : L10n.t("Participants"),
                          systemImage: "person.2")
                }
                if doc.space.mode == .board && (doc.space.state == .active || doc.space.state == .paused) {
                    Button(L10n.t("Save Space")) { showSaveSpaceConfirm = true }
                }
                Button(role: .destructive) {
                    deleteId = id
                    showCloseSpaceConfirm = true
                } label: {
                    Label(L10n.t("Remove"), systemImage: "trash")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if live != nil && doc.space.state == .active {
                Toggle(approvalLabel, isOn: Binding(
                    get: { doc.space.manualApproval == true },
                    set: { enabled in
                        performHostAction { try await spacesManager.setHostedManualApproval(enabled, spaceId: id) }
                    }
                ))
            }
        }
        .onChange(of: live?.inviteId) { _, _ in
            showInviteQR = false
            copiedInvite = false
        }
    }

    private func participantsSection(doc: SharedSpaceDocument) -> some View {
        let id = doc.space.spaceId
        return VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("Participants"))
                .font(.subheadline.weight(.semibold))
            ForEach(spacesManager.waitingGuests[id] ?? []) { guest in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: guest.name)
                        Text(verbatim: String(guest.deviceId.suffix(8))).font(.caption.monospaced())
                    }
                    Spacer()
                    Button(L10n.t("Approve (Viewer)")) {
                        performHostAction {
                            try await spacesManager.decideRequest(spaceId: id, requestId: guest.id, role: .viewer)
                        }
                    }
                    Button(L10n.t("Approve (Member)")) {
                        performHostAction {
                            try await spacesManager.decideRequest(spaceId: id, requestId: guest.id, role: .member)
                        }
                    }
                    Button(L10n.t("Deny"), role: .destructive) {
                        performHostAction {
                            try await spacesManager.decideRequest(spaceId: id, requestId: guest.id, role: nil)
                        }
                    }
                }
            }
            ForEach(doc.members.filter { $0.status == .approved }, id: \.deviceId) { member in
                HStack {
                    Text(verbatim: member.displayName)
                    Spacer()
                    if member.deviceId == doc.space.organizerDeviceId {
                        Image(systemName: "crown")
                    } else {
                        Picker(L10n.t("Role"), selection: Binding(
                            get: { member.role },
                            set: { role in
                                performHostAction {
                                    _ = try spacesManager.changeMemberRole(spaceId: id, targetDeviceId: member.deviceId,
                                                                          newRole: role)
                                }
                            }
                        )) {
                            Text(L10n.t("Member")).tag(SpaceRole.member)
                            Text(L10n.t("Viewer")).tag(SpaceRole.viewer)
                        }
                        .labelsHidden()
                        .frame(width: 100)
                        Button(L10n.t("Revoke"), role: .destructive) {
                            performHostAction {
                                try await spacesManager.revokeHostedDevice(spaceId: id, deviceId: member.deviceId)
                            }
                        }
                    }
                }
                .disabled(spacesManager.hostedInvite(spaceId: id) == nil)
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(colorScheme == .dark ? Color.black.opacity(0.2) : Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct SpaceInvitePopover: View {
    let link: SharedSpaceInviteLink
    @EnvironmentObject private var manager: SharedSpacesManager
    @State private var pin: String?

    var body: some View {
        VStack {
            if manager.hostedInvite(spaceId: link.spaceId) == link, let pin {
                Text(verbatim: pin).font(.title.monospacedDigit()).privacySensitive()
                if SpaceLaunchRoute.invitation(link.shareableURL) == link,
                   let image = ShareView.phoneQR(link.shareableURL) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none).resizable().frame(width: 256, height: 256)
                        .padding(24).background(.white).privacySensitive()
                }
            } else {
                ProgressView()
            }
        }
        .padding()
        .task {
            let value = await manager.hostedPIN(for: link)
            if !Task.isCancelled { pin = value }
        }
        .onDisappear { pin = nil }
    }
}
#else
struct SharedSpacesView: View {
    var body: some View { EmptyView() }
}
#endif
