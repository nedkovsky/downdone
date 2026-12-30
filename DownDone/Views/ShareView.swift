import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

/// Раздел «Поделиться» (`SidebarDestination.share`):
/// единый поток прямой передачи — одноразовая E2E-ссылка (P2P) и/или сохранение `.torrent`-файла
/// с локальной раздачей через `aria2c` (работает без сайта и с любым торрент-клиентом).
struct ShareView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var shareManager: P2PShareSessionManager
    @EnvironmentObject private var torrentShareManager: TorrentShareSessionManager
    @EnvironmentObject private var lanShareManager: LANShareManager

    var isCompact: Bool = false

    @State private var activeSectionTab: SharedSpaceSectionTab = .directTransfer
    @State private var selectedItems: [SelectedShareEntry] = []
    @State private var isDropTargeted = false
    @State private var recipientSlots = DropRecipientSlots()
    @State private var hoveredRecipientID: String?
    @State private var recipientFrames: [String: CGRect] = [:]
    @State private var localError: String?
    @State private var copiedSessionID: UUID?
    @State private var copiedMagnetSessionID: UUID?
    @State private var showShareInfo = false
    @State private var editingFTPPassword = false
    @State private var ftpPasswordDraft = ""
    @State private var ftpSettingsError: String?
    @AppStorage("p2pShareLimitDuration") private var limitShareDuration = false
    @AppStorage("p2pShareDurationHours") private var shareDurationHours = 24
    @State private var shareDurationHoursText = ""

    private var palette: BentoPalette { BentoPalette(colorScheme: colorScheme) }

    private struct SelectedShareEntry: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let name: String
        let isDirectory: Bool
        let sizeBytes: Int64?
    }

    var body: some View {
        GeometryReader { geo in
            let isSplitLayout = !isCompact && geo.size.width >= 720
            let outerPadding: CGFloat = isCompact ? 16 : 24
            let columnSpacing: CGFloat = 16
            let availableWidth = max(320, min(geo.size.width - outerPadding * 2, 1440))
            let notesWidth = max(248, floor((availableWidth - columnSpacing) / 3))
            let mainWidth = max(320, availableWidth - columnSpacing - notesWidth)

            ScrollViewReader { scroll in
                ScrollView {
                    Group {
                        if isSplitLayout {
                            VStack(alignment: .leading, spacing: columnSpacing) {
                                HStack(alignment: .top, spacing: columnSpacing) {
                                    shareMainColumn
                                        .frame(width: mainWidth, alignment: .leading)
                                    notesColumn
                                        .frame(width: notesWidth, alignment: .leading)
                                }
                                .frame(width: availableWidth, alignment: .leading)

                                if hasSessions {
                                    sessionsSection
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .frame(width: availableWidth, alignment: .leading)
                        } else {
                            VStack(alignment: .leading, spacing: isCompact ? 10 : 14) {
                                shareMainColumn
                                notesColumn
                                if hasSessions {
                                    sessionsSection
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .frame(maxWidth: 900, alignment: .leading)
                        }
                    }
                    .padding(outerPadding)
                    .frame(maxWidth: .infinity)
                }
                .background(colorScheme == .dark ? Color(white: 0.105) : palette.canvas)
                .onChange(of: lanShareTransfers.map(\.id)) { previous, current in
                    guard let firstNewTransfer = current.first(where: { !previous.contains($0) }) else { return }
                    scroll.scrollTo(firstNewTransfer, anchor: .top)
                }
                .onChange(of: lanShareManager.mobile.qrURL, initial: true) { _, url in
                    if url != nil { scroll.scrollTo("phone-pairing", anchor: .top) }
                }
            }
        }
        .navigationTitle(L10n.t("Share"))
        .onAppear(perform: addPendingShareURLs)
        #if DEBUG
        .onChange(of: appModel.pendingSpaceInvite, initial: true) { _, invitation in
            if invitation != nil { activeSectionTab = .spaces }
        }
        #endif
        .onChange(of: appModel.pendingShareURLs) { _, newValue in
            guard !newValue.isEmpty else { return }
            addPendingShareURLs()
        }
    }

    private var hasSessions: Bool {
        !shareManager.sessions.isEmpty || !torrentShareManager.sessions.isEmpty || !lanShareTransfers.isEmpty
    }

    private var notesColumn: some View {
        VStack(alignment: .leading, spacing: isCompact ? 10 : 14) {
            LANQuickNotesCard()
        }
    }

    private var shareMainColumn: some View {
        VStack(alignment: .leading, spacing: isCompact ? 10 : 14) {
            #if DEBUG
            Picker(L10n.t("Share Mode"), selection: $activeSectionTab) {
                Text(L10n.t("Direct Transfer")).tag(SharedSpaceSectionTab.directTransfer)
                Text(L10n.t("Spaces")).tag(SharedSpaceSectionTab.spaces)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            #endif

            if activeSectionTab == .spaces {
                #if DEBUG
                if let invitation = appModel.pendingSpaceInvite {
                    SpaceGuestEntry(invitation: invitation, downloads: appModel.downloads) { appModel.pendingSpaceInvite = nil }
                        .id(invitation)
                } else {
                    SharedSpacesView()
                }
                #else
                SharedSpacesView()
                #endif
            } else {
                dropZoneCard

                nearbyDevicesCard
                ftpCard
                internetCard

                if let err = activeError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            localError = nil
                            shareManager.lastError = nil
                            torrentShareManager.lastError = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Dismiss"))
                        .accessibilityLabel(L10n.t("Dismiss"))
                    }
                    .padding(12)
                    .background(cardBackground)
                }

                shareFooter
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeError: String? {
        localError ?? shareManager.lastError ?? torrentShareManager.lastError
    }

    private var shareFooter: some View {
        HStack(spacing: 7) {
            Image(systemName: "lock.shield").foregroundStyle(Color.accentColor)
            Text(L10n.t("Direct P2P") + " · " + L10n.t("No server uploads"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                showShareInfo.toggle()
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("Secure Direct P2P Transfer"))
            .accessibilityLabel(L10n.t("Secure Direct P2P Transfer"))
            .popover(isPresented: $showShareInfo) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Secure Direct P2P Transfer")).font(.headline)
                    Text(L10n.t("Keep DownDone open while the recipient downloads. You can also save a .torrent file — it works without a website and is compatible with any torrent client."))
                    Text(L10n.t("Phone transfers use unencrypted HTTP on this network."))
                }
                .font(.callout)
                .frame(width: 280, alignment: .leading)
                .padding()
            }
        }
        .padding(.horizontal, 4)
    }

    private static let dropZoneSpace = "share-drop-zone"
    private static let mobileRecipientID = "mobile"

    /// Highlight the zone itself only while the pointer is over free space.
    private var isZoneHighlighted: Bool { isDropTargeted && hoveredRecipientID == nil }

    private var dropZoneCard: some View {
        VStack(spacing: 12) {
            if !recipientSlots.isEmpty {
                dropRecipientsRow
            }
            if selectedItems.isEmpty {
                VStack(spacing: 10) {
                    if recipientSlots.isEmpty {
                        Image(systemName: "square.and.arrow.up.on.square")
                            .font(.system(size: 27))
                            .foregroundStyle(isZoneHighlighted ? Color.accentColor : .secondary)
                    }
                    Text(L10n.t("Drag files or folders here"))
                        .font(.headline)
                    Button {
                        chooseFilesOrFolders()
                    } label: {
                        Label(L10n.t("Choose Files or Folders…"), systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, recipientSlots.isEmpty ? 14 : 4)
            } else {
                selectedFiles
            }
        }
        .padding(16)
        .background(isZoneHighlighted ? Color.accentColor.opacity(0.10) : palette.card.opacity(0.56),
                    in: RoundedRectangle(cornerRadius: BentoPalette.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: BentoPalette.cardRadius)
                .strokeBorder(isZoneHighlighted ? Color.accentColor : palette.line,
                              style: StrokeStyle(lineWidth: isZoneHighlighted ? 2 : 1.5, dash: [5, 4]))
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .coordinateSpace(.named(Self.dropZoneSpace))
        .onPreferenceChange(DropRecipientFramesKey.self) { recipientFrames = $0 }
        .onDrop(of: [.fileURL], delegate: ShareDropZoneDelegate(
            isTargeted: $isDropTargeted,
            hoveredID: $hoveredRecipientID,
            hitTest: dropRecipientID(at:),
            onDrop: handleDrop(recipientID:providers:)
        ))
        .onChange(of: connectedRecipients, initial: true) { _, present in
            withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                recipientSlots.update(present: present, freezeDepartures: isDropTargeted)
            }
        }
        .onChange(of: isDropTargeted) { _, targeted in
            guard !targeted else { return }
            hoveredRecipientID = nil
            withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                recipientSlots.update(present: connectedRecipients, freezeDepartures: false)
            }
        }
    }

    private var dropRecipientsRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(palette.green)
                    .frame(width: 6, height: 6)
                Text(L10n.t("Nearby Devices"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                P2PRouteBadge(route: .lan)
            }
            .frame(maxWidth: .infinity)

            CenteredWrapLayout(spacing: 10, rowSpacing: 10) {
                ForEach(recipientSlots.slots) { slot in
                    let canSend = !selectedItems.isEmpty && !slot.isGhost && !isRecipientBusy(slot.id)
                    DropRecipientTile(
                        info: slot.info,
                        isHovered: isDropTargeted && hoveredRecipientID == slot.id && !slot.isGhost,
                        isGhost: slot.isGhost,
                        isBusy: isRecipientBusy(slot.id),
                        palette: palette,
                        onSend: canSend ? { _ = send(selectedItems.map(\.url), toRecipient: slot.id) } : nil
                    )
                    .background {
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: DropRecipientFramesKey.self,
                                value: [slot.id: geo.frame(in: .named(Self.dropZoneSpace))]
                            )
                        }
                    }
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity)

            Text(L10n.t("Drop on a device to send, or anywhere else to add to the list"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 12)
    }

    private var connectedRecipients: [DropRecipientInfo] {
        var recipients = lanShareManager.peers.map {
            DropRecipientInfo(id: Self.recipientID(for: $0), name: $0.name, kind: .computer)
        }
        if let name = lanShareManager.mobile.peerName {
            recipients.append(DropRecipientInfo(id: Self.mobileRecipientID, name: name, kind: .phone))
        }
        return recipients
    }

    private var canSendAsZip: Bool {
        selectedItems.count > 1 || (selectedItems.count == 1 && selectedItems[0].isDirectory)
    }

    private static func recipientID(for peer: LANPeer) -> String { "lan:" + peer.id }

    private func isRecipientBusy(_ id: String) -> Bool {
        id == Self.mobileRecipientID && lanShareManager.mobile.preparing
    }

    /// Live, idle recipient under the pointer; ghosts and busy devices fall through to the zone.
    private func dropRecipientID(at point: CGPoint) -> String? {
        guard let id = recipientFrames.first(where: { $0.value.contains(point) })?.key,
              let slot = recipientSlots.slot(withID: id), !slot.isGhost, !isRecipientBusy(id)
        else { return nil }
        return id
    }

    @discardableResult
    private func send(_ urls: [URL], toRecipient id: String) -> Bool {
        guard !urls.isEmpty else { return false }
        if id == Self.mobileRecipientID {
            guard lanShareManager.mobile.peerName != nil, !lanShareManager.mobile.preparing else { return false }
            lanShareManager.sendToMobile(urls)
            return true
        }
        guard let peer = lanShareManager.peers.first(where: { Self.recipientID(for: $0) == id }) else { return false }
        lanShareManager.send(urls, to: peer)
        return true
    }

    private var selectedFiles: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    selectionHeading
                    Spacer(minLength: 10)
                    selectionActions
                }
                VStack(alignment: .leading, spacing: 8) {
                    selectionHeading
                    selectionActions
                }
            }
            ForEach(selectedItems) { entry in
                HStack(spacing: 10) {
                    Image(systemName: entry.isDirectory ? "folder" : "doc")
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name).font(.callout.weight(.medium))
                        Text(entry.url.deletingLastPathComponent().path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 6)
                    if let size = entry.sizeBytes {
                        Text(FileSizeFormatter.string(for: size))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Button {
                        selectedItems.removeAll { $0.id == entry.id }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("Remove from list"))
                    .accessibilityLabel(L10n.t("Remove from list"))
                }
                .padding(12)
                .background(palette.soft.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
            }
            Text(L10n.t("Drop more files here"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private var selectionHeading: some View {
        HStack(spacing: 8) {
            Text(L10n.t("Selected to Share")).font(.headline)
            Text(selectedSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.soft, in: Capsule())
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var selectionActions: some View {
        HStack(spacing: 8) {
            Button {
                chooseFilesOrFolders()
            } label: {
                Label(L10n.t("Add"), systemImage: "plus")
            }
            .buttonStyle(.bordered)
            if canSendAsZip, !lanShareManager.peers.isEmpty {
                Menu {
                    ForEach(lanShareManager.peers) { peer in
                        Button(peer.name) {
                            lanShareManager.sendAsZip(selectedItems.map(\.url), to: peer)
                        }
                    }
                } label: {
                    Label(L10n.t("Send as ZIP"), systemImage: "archivebox")
                }
                .buttonStyle(.bordered)
                .fixedSize()
                .help(L10n.t("Send as ZIP"))
            }
            Button(L10n.t("Clear")) { selectedItems.removeAll() }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    private var nearbyDevicesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("Nearby Devices")).font(.headline)
                Spacer()
                if lanShareManager.mobile.peerName == nil && !lanShareManager.mobile.pairing {
                    Button {
                        lanShareManager.startMobileSharing()
                    } label: {
                        Label(L10n.t("Connect phone (QR)"), systemImage: "qrcode")
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let error = lanShareManager.discoveryError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if lanShareManager.peers.isEmpty && lanShareManager.mobile.peerName == nil && !lanShareManager.mobile.pairing {
                Text(L10n.t("No nearby devices found."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(lanShareManager.peers) { peer in
                deviceRow(peer.name, detail: peer.os == "macos" ? "macOS · LAN" : "Windows · LAN",
                          icon: "desktopcomputer") {
                    if canSendAsZip {
                        Button(L10n.t("Send as ZIP")) {
                            lanShareManager.sendAsZip(selectedItems.map(\.url), to: peer)
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .help(L10n.t("Send as ZIP"))
                        .disabled(selectedItems.isEmpty)
                    }
                    Button(L10n.t("Send")) { lanShareManager.send(selectedItems.map(\.url), to: peer) }
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .help(L10n.f("Send to %@", peer.name))
                        .disabled(selectedItems.isEmpty)
                }
            }
            mobileSharingControls
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func deviceRow<Actions: View>(
        _ name: String, detail: String, icon: String, @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(palette.soft, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.callout.weight(.medium)).lineLimit(1).help(name)
                HStack(spacing: 5) {
                    Circle().fill(palette.green).frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6, content: actions)
                VStack(alignment: .trailing, spacing: 6, content: actions)
            }
        }
        .padding(10)
        .background(palette.soft.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
    }

    private var internetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("Share via Internet")).font(.headline)
                Spacer()
                Text(L10n.t("Direct P2P")).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Toggle(L10n.t("Limit sharing duration"), isOn: $limitShareDuration)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                if limitShareDuration {
                    TextField("24", text: $shareDurationHoursText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                        .monospacedDigit()
                        .onChange(of: shareDurationHoursText) { _, newValue in
                            let filtered = newValue.filter(\.isNumber)
                            if filtered != newValue {
                                shareDurationHoursText = filtered
                                return
                            }
                            if let parsed = Int(filtered), parsed >= 1 {
                                shareDurationHours = min(P2PShareConstants.maxShareDurationHours, parsed)
                            }
                        }
                    Text(L10n.t("hr"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if !limitShareDuration {
                Text(L10n.t("Unlimited — stays active until you stop or delete the share."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { createLinkButton; saveTorrentButton }
                VStack(spacing: 8) { createLinkButton; saveTorrentButton }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
        .onAppear {
            if shareDurationHoursText.isEmpty {
                shareDurationHoursText = String(max(1, min(P2PShareConstants.maxShareDurationHours, shareDurationHours)))
            }
        }
    }

    private var createLinkButton: some View {
        Button(action: createShareLink) {
            Label(shareManager.isCreating ? L10n.t("Creating link…") : L10n.t("Create Link"),
                  systemImage: "link")
                .fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .help(L10n.t("Create a one-time direct P2P link for the selected files"))
        .disabled(selectedItems.isEmpty || shareManager.isCreating)
    }

    private var saveTorrentButton: some View {
        Button {
            createTorrentShare(from: selectedItems.map(\.url), suggestedName: suggestedTorrentDisplayName, clearSelection: true)
        } label: {
            Label(torrentShareManager.isCreating ? L10n.t("Creating .torrent…") : L10n.t("Save .torrent…"),
                  systemImage: "arrow.down.doc")
                .fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .help(L10n.t("Create a .torrent file and start seeding locally"))
        .disabled(selectedItems.isEmpty || torrentShareManager.isCreating)
    }

    @ViewBuilder
    private var mobileSharingControls: some View {
        let mobile = lanShareManager.mobile
        if let name = mobile.peerName {
            deviceRow(name, detail: "LAN", icon: "iphone") {
                if mobile.preparing { ProgressView().controlSize(.small) }
                Button(L10n.t("Send")) { lanShareManager.sendToMobile(selectedItems.map(\.url)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedItems.isEmpty || mobile.preparing)
                Button(L10n.t("Disconnect")) { lanShareManager.stopMobileSharing() }
                    .buttonStyle(.bordered)
            }
        } else if mobile.pairing {
            VStack(alignment: .leading, spacing: 8) {
                if let url = mobile.qrURL, let qr = Self.phoneQR(url) {
                    PhonePairingImage(image: qr)
                    Text(L10n.t("Scan with your phone’s camera on the same local network."))
                    Text(L10n.t("Phone transfers use unencrypted HTTP on this network."))
                        .foregroundStyle(.secondary)
                    Text(url.absoluteString)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Button(L10n.t("Cancel")) { lanShareManager.stopMobileSharing() }
            }
            .font(.callout)
            .id("phone-pairing")
        }

        if let error = mobile.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    static func phoneQR(_ url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }

    private var ftpCard: some View {
        let ftp = lanShareManager.ftp
        let running = !ftp.starting && ftp.settings != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("FTP").font(.headline)
                Spacer()
                if ftp.settings != nil || ftp.starting {
                    if ftp.starting { ProgressView().controlSize(.small) }
                    Button(L10n.t("Stop FTP")) {
                        ftpSettingsError = nil
                        lanShareManager.stopFTPSharing()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(L10n.t("Start FTP")) { chooseFTPFolder(starting: true) }
                        .buttonStyle(.bordered)
                }
            }
            if running, let settings = ftp.settings {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    ftpField(L10n.t("Server address"), settings.host)
                    ftpField(L10n.t("Port"), String(settings.port))
                    ftpField(L10n.t("Username"), settings.username)
                    ftpField(L10n.t("Password"), settings.password)
                    ftpField(L10n.t("Remote folder"), "/")
                    ftpField(L10n.t("Save to"), settings.destination.path)
                }
                .font(.callout)
                Text(L10n.t("FTP uses no encryption. Use it on a trusted local network."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { ftpSettingsButtons }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { ftpSettingsButtons }
            }
            if let photo = ftp.latestPhoto {
                Text(L10n.t("Latest photo"))
                    .font(.subheadline.weight(.semibold))
                Image(decorative: photo.image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 360)
                    .accessibilityHidden(true)
                Text(photo.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if editingFTPPassword { ftpPasswordEditor(running: running) }
            if let error = ftpSettingsError ?? ftp.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    @ViewBuilder
    private var ftpSettingsButtons: some View {
        Button(L10n.t("Change Password")) {
            ftpSettingsError = nil
            ftpPasswordDraft = ""
            editingFTPPassword = true
        }
        .buttonStyle(.bordered)
        .disabled(lanShareManager.ftp.starting || editingFTPPassword)
        if !lanShareManager.ftp.starting, lanShareManager.ftp.settings != nil {
            Button(L10n.t("Change Folder…")) { chooseFTPFolder(starting: false) }
                .buttonStyle(.bordered)
        }
    }

    private func ftpPasswordEditor(running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(L10n.t("Password"), text: $ftpPasswordDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveFTPPassword)
            Text(L10n.t("Use 6–64 ASCII characters without spaces."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if running {
                Text(L10n.t("Clients reconnect with the new password after current uploads finish."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(L10n.t("Cancel")) {
                    editingFTPPassword = false
                    ftpPasswordDraft = ""
                    ftpSettingsError = nil
                }
                .buttonStyle(.bordered)
                Button(L10n.t("Save"), action: saveFTPPassword)
                    .buttonStyle(.borderedProminent)
                    .disabled(!FTPShareServer.isValidPassword(ftpPasswordDraft) || lanShareManager.ftp.starting)
            }
        }
    }

    private func saveFTPPassword() {
        guard FTPShareServer.isValidPassword(ftpPasswordDraft), !lanShareManager.ftp.starting else { return }
        do {
            try lanShareManager.changeFTPPassword(ftpPasswordDraft)
            ftpPasswordDraft = ""
            editingFTPPassword = false
            ftpSettingsError = nil
        } catch {
            ftpSettingsError = error.localizedDescription
        }
    }

    private func ftpField(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospaced().textSelection(.enabled)
        }
    }

    private func chooseFTPFolder(starting: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = starting ? L10n.t("Start FTP") : L10n.t("Select")
        panel.message = L10n.t("Choose a folder for incoming FTP files.")
        panel.directoryURL = lanShareManager.ftp.settings?.destination
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        ftpSettingsError = nil
        if starting {
            lanShareManager.startFTPSharing(at: destination)
        } else {
            do { try lanShareManager.changeFTPDestination(destination) }
            catch { ftpSettingsError = error.localizedDescription }
        }
    }

    // MARK: - Sessions list

    private var lanShareTransfers: [LANTransferItem] {
        lanShareManager.transfers.filter {
            !$0.isIncoming || $0.isFTP || $0.state == .interrupted || lanShareManager.isResumeTransfer($0.id)
        }
    }

    private var sessionsSection: some View {
        let totalActive = shareManager.activeSessionsCount + torrentShareManager.activeSessionsCount
            + lanShareTransfers.filter(\.isActiveLANShare).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(L10n.t("Transfers"))
                    .font(.headline)
                Spacer()
                if totalActive > 0 {
                    Text(L10n.f("Active: %lld", totalActive))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            VStack(spacing: 12) {
                ForEach(lanShareTransfers) { transfer in
                    LANShareTransferCard(
                        transfer: transfer,
                        onCancel: { lanShareManager.cancel(transfer.id) },
                        onResume: { lanShareManager.resume(transfer.id) },
                        onRemove: { lanShareManager.remove(transfer.id) }
                    )
                    .id(transfer.id)
                }

                ForEach(torrentShareManager.sessions) { session in
                    TorrentShareSessionCard(
                        session: session,
                        isMagnetCopied: copiedMagnetSessionID == session.id,
                        onSaveTorrent: {
                            _ = torrentShareManager.exportTorrentFile(sessionID: session.id)
                        },
                        onRevealTorrent: {
                            torrentShareManager.revealTorrentFile(sessionID: session.id)
                        },
                        onCopyMagnet: {
                            copyMagnet(for: session)
                        },
                        onStop: {
                            Task { await torrentShareManager.stop(sessionID: session.id) }
                        },
                        onRemove: {
                            _ = torrentShareManager.removeSession(sessionID: session.id)
                        },
                        onOpenP2PSettings: {
                            appModel.openP2PConnectivitySettings()
                        }
                    )
                }

                ForEach(shareManager.sessions) { session in
                    ShareSessionCard(
                        session: session,
                        isCopied: copiedSessionID == session.id,
                        isCreatingTorrent: torrentShareManager.isCreating,
                        onCopyLink: { copyLink(for: session) },
                        onSaveTorrent: {
                            createTorrentShare(
                                from: session.sourceURLs,
                                suggestedName: session.shareName,
                                clearSelection: false
                            )
                        },
                        onRevoke: {
                            Task { await shareManager.revoke(sessionID: session.id) }
                        },
                        onRemove: {
                            _ = shareManager.removeSession(sessionID: session.id)
                        },
                        onExtend: {
                            Task { _ = await shareManager.extendResumeWindow(sessionID: session.id) }
                        },
                        onRestartShare: {
                            Task {
                                do {
                                    let newSession = try await shareManager.restartShare(sessionID: session.id)
                                    copyLink(for: newSession)
                                } catch {
                                    localError = error.localizedDescription
                                }
                            }
                        },
                        onOpenP2PSettings: {
                            appModel.openP2PConnectivitySettings()
                        }
                    )
                }
            }
        }
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Helpers

    private func addPendingShareURLs() {
        let pending = appModel.consumePendingShareURLs()
        if !pending.isEmpty {
            addURLs(pending)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(colorScheme == .dark ? Color(white: 0.135) : palette.card)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(palette.line)
    }

    private var selectedSummaryText: String {
        let countText = ItemCountFormatter.string(selectedItems.count)
        let knownBytes = selectedItems.compactMap(\.sizeBytes).reduce(Int64(0), +)
        if knownBytes > 0 {
            return "\(countText) · \(FileSizeFormatter.string(for: knownBytes))"
        }
        return countText
    }

    private func chooseFilesOrFolders() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("Choose files or folders to share")
        panel.prompt = L10n.t("Choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK else { return }
        addURLs(panel.urls)
    }

    /// Drop on a live recipient sends the dropped items to it; anywhere else adds them to the list.
    private func handleDrop(recipientID: String?, providers: [NSItemProvider]) {
        let collector = DroppedFileURLCollector(expected: providers.count) { urls in
            guard !urls.isEmpty else { return }
            if let recipientID, send(urls, toRecipient: recipientID) { return }
            addURLs(urls)
        }
        for (index, provider) in providers.enumerated() {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                let fileURL = url?.isFileURL == true ? url : nil
                Task { @MainActor in collector.add(fileURL, at: index) }
            }
        }
    }

    private func addURLs(_ urls: [URL]) {
        localError = nil
        var existingPaths = Set(selectedItems.map { $0.url.standardizedFileURL.path })
        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            guard !existingPaths.contains(url.path) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let sizeBytes: Int64?
            if isDir.boolValue {
                sizeBytes = nil
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value
            }
            existingPaths.insert(url.path)
            selectedItems.append(
                SelectedShareEntry(
                    url: url,
                    name: url.lastPathComponent,
                    isDirectory: isDir.boolValue,
                    sizeBytes: sizeBytes
                )
            )
        }
    }

    private func createShareLink() {
        let submitted = selectedItems
        let urls = submitted.map(\.url)
        guard !urls.isEmpty else { return }
        localError = nil
        let durationHours: Int?
        if limitShareDuration {
            let parsed = Int(shareDurationHoursText) ?? shareDurationHours
            let clamped = max(1, min(P2PShareConstants.maxShareDurationHours, parsed))
            shareDurationHours = clamped
            shareDurationHoursText = String(clamped)
            durationHours = clamped
        } else {
            durationHours = nil
        }
        Task {
            do {
                let item = try await shareManager.createShare(from: urls, durationHours: durationHours)
                let submittedIDs = Set(submitted.map(\.id))
                selectedItems.removeAll { submittedIDs.contains($0.id) }
                copyLink(for: item)
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private var suggestedTorrentDisplayName: String {
        if selectedItems.count == 1, let first = selectedItems.first {
            return first.name
        }
        return "DownDone-Share"
    }

    private func promptSaveTorrentURL(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = L10n.t("Save Torrent File")
        panel.prompt = L10n.t("Save")
        panel.nameFieldStringValue = TorrentShareSessionManager.safeTorrentFilename(for: suggestedName)
        panel.canCreateDirectories = true
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func createTorrentShare(from urls: [URL], suggestedName: String, clearSelection: Bool) {
        guard !urls.isEmpty else { return }
        let submittedIDs = Set(clearSelection ? selectedItems.map(\.id) : [])
        localError = nil
        // Сначала спрашиваем пользователя, куда сохранить .torrent.
        // Если нажата «Отмена», файл не создаётся и раздача не запускается.
        guard let destinationURL = promptSaveTorrentURL(suggestedName: suggestedName) else {
            return
        }
        Task {
            do {
                _ = try await torrentShareManager.createAndSeed(
                    from: urls,
                    autoStopAfterOneCopy: true,
                    saveTorrentTo: destinationURL
                )
                selectedItems.removeAll { submittedIDs.contains($0.id) }
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func copyLink(for session: P2PShareSessionItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.shareableURL.absoluteString, forType: .string)
        copiedSessionID = session.id
        let copiedID = session.id
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedSessionID == copiedID {
                copiedSessionID = nil
            }
        }
    }

    private func copyMagnet(for session: TorrentShareSessionItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.magnetURI, forType: .string)
        copiedMagnetSessionID = session.id
        let copiedID = session.id
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedMagnetSessionID == copiedID {
                copiedMagnetSessionID = nil
            }
        }
    }
}

// MARK: - Drop zone recipients

private struct DropRecipientFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Tracks the pointer over the whole drop zone and resolves the single recipient under it.
private struct ShareDropZoneDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    @Binding var hoveredID: String?
    let hitTest: (CGPoint) -> String?
    let onDrop: (_ recipientID: String?, _ providers: [NSItemProvider]) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.fileURL])
    }

    func dropEntered(info: DropInfo) {
        isTargeted = true
        updateHover(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateHover(info)
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        hoveredID = nil
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        let target = hitTest(info.location)
        // Send only to the recipient the user saw highlighted; a tile that slid under a
        // motionless pointer at the last moment falls back to adding to the list.
        let recipient = target != nil && target == hoveredID ? target : nil
        let providers = info.itemProviders(for: [.fileURL])
        hoveredID = nil
        isTargeted = false
        guard !providers.isEmpty else { return false }
        onDrop(recipient, providers)
        return true
    }

    private func updateHover(_ info: DropInfo) {
        let id = hitTest(info.location)
        if hoveredID != id { hoveredID = id }
    }
}

/// Collects asynchronously loaded file URLs and delivers them once, in drop order.
@MainActor
final class DroppedFileURLCollector {
    private var urls: [URL?]
    private var remaining: Int
    private let completion: @MainActor ([URL]) -> Void

    init(expected: Int, completion: @escaping @MainActor ([URL]) -> Void) {
        urls = Array(repeating: nil, count: expected)
        remaining = expected
        self.completion = completion
        if expected == 0 { completion([]) }
    }

    func add(_ url: URL?, at index: Int) {
        guard remaining > 0, urls.indices.contains(index) else { return }
        urls[index] = url
        remaining -= 1
        if remaining == 0 { completion(urls.compactMap { $0 }) }
    }
}

/// Lays out fixed-size tiles in centered rows, wrapping when the width runs out.
private struct CenteredWrapLayout: Layout {
    var spacing: CGFloat
    var rowSpacing: CGFloat

    private func rows(for subviews: Subviews, maxWidth: CGFloat) -> [[(index: Int, size: CGSize)]] {
        var rows: [[(index: Int, size: CGSize)]] = [[]]
        var rowWidth: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].isEmpty ? size.width : rowWidth + spacing + size.width
            if needed > maxWidth, !rows[rows.count - 1].isEmpty {
                rows.append([(index, size)])
                rowWidth = size.width
            } else {
                rows[rows.count - 1].append((index, size))
                rowWidth = needed
            }
        }
        return rows
    }

    private func width(of row: [(index: Int, size: CGSize)]) -> CGFloat {
        row.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max(0, row.count - 1))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, maxWidth: proposal.width ?? .infinity)
        let height = rows.reduce(0) { $0 + ($1.map(\.size.height).max() ?? 0) }
            + rowSpacing * CGFloat(max(0, rows.count - 1))
        let widest = rows.map(width(of:)).max() ?? 0
        return CGSize(width: proposal.width ?? widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, maxWidth: bounds.width) {
            var x = bounds.minX + max(0, (bounds.width - width(of: row)) / 2)
            let rowHeight = row.map(\.size.height).max() ?? 0
            for item in row {
                subviews[item.index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += rowHeight + rowSpacing
        }
    }
}

/// AirDrop-style recipient: a round device icon with its name and LAN online state.
private struct DropRecipientTile: View {
    let info: DropRecipientInfo
    let isHovered: Bool
    let isGhost: Bool
    let isBusy: Bool
    let palette: BentoPalette
    /// Present when clicking sends the current list to this recipient.
    let onSend: (() -> Void)?

    @State private var isPointerHovering = false

    var body: some View {
        Group {
            if let onSend {
                Button(action: onSend) { content }
                    .buttonStyle(.plain)
                    .help(L10n.f("Send to %@", info.name))
            } else {
                content
                    .help(isGhost ? L10n.t("Unavailable") : info.name)
            }
        }
        .onHover { isPointerHovering = $0 }
        .opacity(isGhost ? 0.38 : 1)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(info.name), \(L10n.t("LAN"))")
        .accessibilityValue(isGhost ? L10n.t("Unavailable") : "")
        .accessibilityAddTraits(onSend != nil ? .isButton : [])
    }

    private var content: some View {
        let pointerActive = isPointerHovering && onSend != nil && !isHovered && !isGhost
        return VStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle()
                        .fill(
                            isHovered
                                ? Color.accentColor
                                : (isGhost
                                    ? palette.soft
                                    : palette.green.opacity(pointerActive ? 0.26 : 0.17))
                        )
                    Circle()
                        .strokeBorder(
                            isHovered
                                ? Color.accentColor
                                : (isGhost
                                    ? palette.line
                                    : palette.green.opacity(pointerActive ? 0.85 : 0.58)),
                            lineWidth: isHovered ? 2 : 1.5
                        )
                    Image(systemName: info.kind == .phone ? "iphone" : "desktopcomputer")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(isHovered ? Color.white : (isGhost ? Color.secondary : palette.green))
                        .opacity(isBusy ? 0.3 : 1)
                    if isBusy {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: 54, height: 54)

                if !isGhost {
                    Circle()
                        .fill(isHovered ? Color.accentColor : palette.green)
                        .frame(width: 12, height: 12)
                        .overlay {
                            Circle()
                                .strokeBorder(palette.card, lineWidth: 2)
                        }
                        .offset(x: -1, y: -1)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                Circle()
                    .strokeBorder(Color.accentColor.opacity(isHovered ? 0.38 : 0), lineWidth: 4)
                    .padding(-5)
            }
            .scaleEffect(isHovered ? 1.08 : (pointerActive ? 1.03 : 1))

            Text(info.name)
                .font(.caption.weight(isHovered ? .semibold : .medium))
                .foregroundStyle(isHovered ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(width: 88)
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? Color.accentColor.opacity(0.10) : (pointerActive ? palette.green.opacity(0.10) : Color.clear))
        )
        .contentShape(Rectangle())
    }
}

private extension LANTransferItem {
    var isActiveLANShare: Bool {
        switch state {
        case .preparing, .waiting, .transferring: true
        case .completed, .declined, .cancelled, .failed, .interrupted: false
        }
    }

    var lanShareTitle: String {
        switch state {
        case .preparing: L10n.t("Preparing…")
        case .waiting: L10n.t("Waiting for recipient to accept…")
        case .transferring: isIncoming ? L10n.t("Receiving…") : L10n.t("Sending…")
        case .completed: L10n.t("Completed")
        case .declined: L10n.t("Declined")
        case .cancelled: L10n.t("Cancelled")
        case .failed: L10n.t("Failed")
        case .interrupted: L10n.t("Interrupted")
        }
    }
}

private struct LANShareTransferCard: View {
    let transfer: LANTransferItem
    let onCancel: () -> Void
    let onResume: () -> Void
    let onRemove: () -> Void

    @State private var isCardHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: transfer.isIncoming ? "arrow.down.circle" : "arrow.up.circle")
                    .font(.title2)
                    .foregroundStyle(.green)

                VStack(alignment: .leading, spacing: 3) {
                    Text(transfer.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(transfer.peerName)
                            .lineLimit(1)
                        Text("·")
                        Text(transfer.lanShareTitle)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                P2PRouteBadge(route: .lan)
                    .fixedSize()
                Spacer(minLength: 0)

                if transfer.isActiveLANShare {
                    ShareActionIconButton(
                        systemImage: "xmark.circle",
                        help: L10n.t("Cancel"),
                        accessibilityLabel: L10n.t("Cancel"),
                        action: onCancel
                    )
                } else {
                    ShareActionIconButton(
                        systemImage: "xmark",
                        help: L10n.t("Remove from list"),
                        accessibilityLabel: L10n.t("Remove from list"),
                        action: onRemove
                    )
                }
            }

            if transfer.state == .transferring || transfer.state == .completed {
                progressRow
            }

            if transfer.state == .interrupted {
                Button(L10n.t("Continue")) { onResume() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            if let error = transfer.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .cardStyle()
        .onHover { isCardHovering = $0 }
        .zIndex(isCardHovering ? 50 : 0)
    }

    private var progressRow: some View {
        let total = Double(max(transfer.totalBytes, 1))
        let value = transfer.state == .completed ? total : Double(min(transfer.bytes, transfer.totalBytes))
        return VStack(alignment: .leading, spacing: 4) {
            if transfer.isFTP && transfer.state == .transferring && transfer.totalBytes == 0 {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: value, total: total).progressViewStyle(.linear)
            }

            HStack {
                let sent = DownloadFormatter.bytes(Int64(clamping: transfer.bytes)) ?? "0 B"
                let total = DownloadFormatter.bytes(Int64(clamping: transfer.totalBytes)) ?? "0 B"
                Text(transfer.isFTP ? L10n.f("Received %@", sent) : L10n.f("Uploaded %@ / %@", sent, total))
                Spacer()
                if transfer.state == .transferring, let speed = DownloadFormatter.speed(transfer.bytesPerSecond) {
                    Text(transfer.isIncoming ? "↓ \(speed)" : "↑ \(speed)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }
}

private struct TorrentShareSessionCard: View {
    let session: TorrentShareSessionItem
    let isMagnetCopied: Bool
    let onSaveTorrent: () -> Void
    let onRevealTorrent: () -> Void
    let onCopyMagnet: () -> Void
    let onStop: () -> Void
    let onRemove: () -> Void
    let onOpenP2PSettings: () -> Void

    @State private var isCardHovering = false

    var body: some View {
        Group {
            if session.state.isActive {
                TimelineView(.periodic(from: .now, by: 2)) { context in
                    cardBody(now: context.date)
                }
            } else {
                cardBody(now: Date())
            }
        }
        .onHover { isCardHovering = $0 }
        .zIndex(isCardHovering ? 50 : 0)
    }

    private func cardBody(now: Date) -> some View {
        let phase = session.activityPhase(at: now)
        let idle = session.idleDuration(at: now)
        let isWarningPhase = session.state == .seeding
            && (phase == .stalled || (phase == .peersIdle && idle >= 8))

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: FileIconProvider.icon(forName: session.displayName, isDirectory: session.fileCount > 1))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(session.displayName)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(".torrent")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize()
                        if session.state.isActive {
                            TorrentPrivacyIcons(privacy: session.privacy)
                                .fixedSize()
                        }
                    }

                    HStack(spacing: 6) {
                        Text(ItemCountFormatter.string(session.fileCount))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("·")
                        Text(DownloadFormatter.bytes(session.totalSize) ?? FileSizeFormatter.string(for: session.totalSize))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("·")
                        Text(statusTitle(phase: phase, idle: idle))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(statusColor(phase: phase, idle: idle))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    ShareActionIconButton(
                        systemImage: "square.and.arrow.down",
                        help: L10n.t("Save .torrent…"),
                        accessibilityLabel: L10n.t("Save .torrent")
                    ) {
                        onSaveTorrent()
                    }

                    ShareActionIconButton(
                        systemImage: isMagnetCopied ? "checkmark" : "link",
                        help: isMagnetCopied ? L10n.t("Magnet link copied") : L10n.t("Copy magnet link"),
                        accessibilityLabel: L10n.t("Copy magnet link"),
                        tint: isMagnetCopied ? .green : nil
                    ) {
                        onCopyMagnet()
                    }

                    ShareActionIconButton(
                        systemImage: "folder",
                        help: L10n.t("Show .torrent in Finder"),
                        accessibilityLabel: L10n.t("Show .torrent in Finder")
                    ) {
                        onRevealTorrent()
                    }

                    if session.state.isActive {
                        ShareActionIconButton(
                            systemImage: "stop.fill",
                            help: L10n.t("Stop sharing"),
                            accessibilityLabel: L10n.t("Stop sharing"),
                            tint: .red
                        ) {
                            onStop()
                        }
                    } else {
                        ShareActionIconButton(
                            systemImage: "xmark",
                            help: L10n.t("Remove from list"),
                            accessibilityLabel: L10n.t("Remove from list")
                        ) {
                            onRemove()
                        }
                    }
                }
            }

            if session.state.isActive || session.state == .completed {
                VStack(alignment: .leading, spacing: 4) {
                    if session.autoStopAfterOneCopy || session.state == .completed {
                        ProgressView(value: session.uploadProgress, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(progressTint(isWarningPhase: isWarningPhase))
                    }

                    HStack(spacing: 8) {
                        let uploadedStr = DownloadFormatter.bytes(session.uploadedBytes) ?? "0 B"
                        let totalStr = DownloadFormatter.bytes(session.totalSize) ?? "0 B"
                        Text(L10n.f("Uploaded %@ / %@", uploadedStr, totalStr))
                            .monospacedDigit()
                            .lineLimit(1)
                        Spacer()
                        if session.state.isActive {
                            peersLabel
                            Text("·")
                            let speedText = DownloadFormatter.speed(session.uploadSpeedBytesPerSec) ?? "0 B/s"
                            Text("↑ \(speedText)")
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if session.state == .seeding, session.errorMessage == nil,
               let hint = diagnosticHint(phase: phase, idle: idle) {
                Label(hint, systemImage: isWarningPhase ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(isWarningPhase ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage = session.errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if isWarningPhase {
                P2PConnectivitySuggestionBanner(mode: .torrent, onOpenSettings: onOpenP2PSettings)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    @ViewBuilder
    private var peersLabel: some View {
        if session.activeUploadPeerCount > 0 {
            Text(L10n.f("Peers: %lld (%lld receiving)", session.peerCount, session.activeUploadPeerCount))
                .monospacedDigit()
                .lineLimit(1)
        } else if session.peerCount > 0 {
            Text(L10n.f("Peers: %lld (0 receiving)", session.peerCount))
                .monospacedDigit()
                .lineLimit(1)
                .hoverTooltip(
                    L10n.t("Public trackers and DHT can temporarily connect discovery peers that do not download."),
                    alignment: .topTrailing
                )
        } else {
            Text(L10n.f("Peers: %lld", session.peerCount))
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private func progressTint(isWarningPhase: Bool) -> Color? {
        if session.state == .completed { return .green }
        if isWarningPhase { return .orange }
        return nil
    }

    private func statusTitle(phase: TorrentShareActivityPhase, idle: TimeInterval) -> String {
        guard session.state == .seeding else { return session.state.title }
        switch phase {
        case .preparing:
            return L10n.t("Starting seeding…")
        case .uploading:
            return L10n.t("Seeding")
        case .waitingForPeers:
            return L10n.t("Waiting for recipient")
        case .peersIdle:
            return idle >= 8 ? L10n.t("Connected, no upload") : L10n.t("Waiting for recipient")
        case .stalled:
            return L10n.t("Stalled")
        }
    }

    private func statusColor(phase: TorrentShareActivityPhase, idle: TimeInterval) -> Color {
        switch session.state {
        case .starting:
            return .secondary
        case .seeding:
            switch phase {
            case .preparing, .waitingForPeers:
                return .secondary
            case .uploading:
                return .accentColor
            case .peersIdle:
                return idle >= 8 ? .orange : .secondary
            case .stalled:
                return .orange
            }
        case .completed:
            return .green
        case .stopped:
            return .secondary
        case .failed:
            return .red
        }
    }

    private func diagnosticHint(phase: TorrentShareActivityPhase, idle: TimeInterval) -> String? {
        switch phase {
        case .peersIdle where idle >= 8:
            let base = L10n.t("Peers are connected, but none are downloading. Public trackers and DHT often connect temporary discovery peers. If the recipient cannot start downloading, NAT/firewall may be blocking a direct BitTorrent connection — try a Direct P2P link or set a forwarded port in BitTorrent settings.")
            if session.privacy.requireEncryption {
                return base + " " + L10n.t("Encrypted peer connections are required in BitTorrent settings; disable if the recipient's client does not support encryption.")
            }
            return base
        case .waitingForPeers where idle >= 15:
            return L10n.t("No peers connected yet. Keep DownDone open while the recipient downloads. If both devices are behind NAT without port forwarding, try a Direct P2P link or set a forwarded port in BitTorrent settings.")
        case .stalled where idle >= 12:
            return L10n.t("Upload stalled — the recipient is not requesting data right now. Transfer will resume automatically when the recipient reconnects.")
        case .preparing where idle >= 8:
            return L10n.t("Preparing local file for seeding…")
        default:
            return nil
        }
    }
}

private struct ShareSessionCard: View {
    let session: P2PShareSessionItem
    let isCopied: Bool
    let isCreatingTorrent: Bool
    let onCopyLink: () -> Void
    let onSaveTorrent: () -> Void
    let onRevoke: () -> Void
    let onRemove: () -> Void
    let onExtend: () -> Void
    let onRestartShare: () -> Void
    let onOpenP2PSettings: () -> Void

    @State private var isCardHovering = false

    var body: some View {
        Group {
            if session.state == .transferring {
                TimelineView(.periodic(from: .now, by: 2)) { context in
                    cardBody(now: context.date)
                }
            } else if case .interrupted = session.state {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    cardBody(now: context.date)
                }
            } else {
                cardBody(now: Date())
            }
        }
        .onHover { isCardHovering = $0 }
        .zIndex(isCardHovering ? 50 : 0)
    }

    private func cardBody(now: Date) -> some View {
        let isStalled = session.state == .transferring
            && session.speedBytesPerSec == nil
            && now.timeIntervalSince(session.lastProgressAt ?? session.createdAt) >= 12

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: FileIconProvider.icon(forName: session.shareName, isDirectory: session.fileCount > 1))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 3) {
                    Text(session.shareName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Text(ItemCountFormatter.string(session.fileCount))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("·")
                        let totalBytes = Int64(min(session.totalSize, UInt64(Int64.max)))
                        Text(DownloadFormatter.bytes(totalBytes) ?? FileSizeFormatter.string(for: totalBytes))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("·")
                        statusPill
                            .fixedSize(horizontal: true, vertical: false)
                        if let route = session.route {
                            P2PRouteBadge(route: route)
                                .fixedSize()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if session.state.isActive {
                        ShareActionIconButton(
                            systemImage: isCopied ? "checkmark" : "doc.on.doc",
                            help: isCopied ? L10n.t("Link copied") : L10n.t("Copy link"),
                            accessibilityLabel: L10n.t("Copy link"),
                            tint: isCopied ? .green : nil
                        ) {
                            onCopyLink()
                        }

                        if !session.sourceURLs.isEmpty {
                            ShareActionIconButton(
                                systemImage: "square.and.arrow.down",
                                help: L10n.t("Create a .torrent file for these files and start seeding"),
                                accessibilityLabel: L10n.t("Save .torrent"),
                                disabled: isCreatingTorrent
                            ) {
                                onSaveTorrent()
                            }
                        }

                        ShareActionIconButton(
                            systemImage: "stop.fill",
                            help: L10n.t("Revoke link and stop sharing"),
                            accessibilityLabel: L10n.t("Revoke"),
                            tint: .red
                        ) {
                            onRevoke()
                        }
                    } else {
                        if !session.sourceURLs.isEmpty, session.state != .completed {
                            ShareActionIconButton(
                                systemImage: "arrow.clockwise",
                                help: L10n.t("Create a new one-time link for these files"),
                                accessibilityLabel: L10n.t("Share again")
                            ) {
                                onRestartShare()
                            }
                        }
                        ShareActionIconButton(
                            systemImage: "xmark",
                            help: L10n.t("Remove from list"),
                            accessibilityLabel: L10n.t("Remove from list")
                        ) {
                            onRemove()
                        }
                    }
                }
            }

            if showProgressBar {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: session.progress, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(isStalled ? .orange : nil)

                    HStack(spacing: 8) {
                        let sentStr = DownloadFormatter.bytes(Int64(min(session.bytesSent, UInt64(Int64.max)))) ?? "0 B"
                        let totalStr = DownloadFormatter.bytes(Int64(min(session.totalSize, UInt64(Int64.max)))) ?? "0 B"
                        Text("\(sentStr) / \(totalStr)")
                            .monospacedDigit()
                        if let pct = DownloadFormatter.percent(session.progress) {
                            Text("(\(pct))")
                                .monospacedDigit()
                        }
                        Spacer()
                        if session.state == .transferring {
                            Text(DownloadFormatter.speed(session.speedBytesPerSec) ?? "0 B/s")
                                .monospacedDigit()
                        } else if let speed = DownloadFormatter.speed(session.speedBytesPerSec) {
                            Text(speed)
                                .monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if isStalled, session.errorMessage == nil {
                Label(
                    L10n.t("Transfer stalled — waiting for the recipient's connection to respond."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if case .interrupted(let resumeExp) = session.state {
                let isUnlimitedOpen = session.isUnlimited && resumeExp == nil
                let isResumeWindowExpired = !isUnlimitedOpen && (resumeExp.map { $0 <= now } ?? false)
                if isUnlimitedOpen {
                    Label(
                        L10n.t("Connection interrupted. The recipient can resume the download using the same link at any time while DownDone remains open."),
                        systemImage: "arrow.clockwise.circle"
                    )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if !session.sourceURLs.isEmpty {
                        HStack(spacing: 8) {
                            Button {
                                onRestartShare()
                            } label: {
                                Label(L10n.t("New link"), systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .hoverTooltip(L10n.t("Create a new one-time link for these files"))
                        }
                    }
                } else if isResumeWindowExpired {
                    Label(
                        L10n.t("Resume window expired. Create a new link to share these files again."),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if !session.sourceURLs.isEmpty {
                        HStack(spacing: 8) {
                            Button {
                                onRestartShare()
                            } label: {
                                Label(L10n.t("New link"), systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .hoverTooltip(L10n.t("Create a new one-time link for these files"))
                        }
                    }
                } else {
                    let expText = resumeExp.map {
                        L10n.f("until %@", $0.formatted(date: .omitted, time: .shortened))
                    } ?? L10n.t("for up to 6 hours")
                    Label(
                        L10n.f("Connection interrupted. The recipient can resume the download using the same link %@ while DownDone remains open.", expText),
                        systemImage: "arrow.clockwise.circle"
                    )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button {
                            onExtend()
                        } label: {
                            Label(L10n.t("Extend (+6 h)"), systemImage: "clock.arrow.circlepath")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .hoverTooltip(L10n.t("Extend the resume window by 6 hours (keeps the same link)"))

                        if !session.sourceURLs.isEmpty {
                            Button {
                                onRestartShare()
                            } label: {
                                Label(L10n.t("New link"), systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .hoverTooltip(L10n.t("Create a new one-time link for these files"))
                        }
                    }
                }
            }

            if let errorMessage = session.errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if session.isConnectivityError || (isStalled && session.errorMessage == nil) {
                P2PConnectivitySuggestionBanner(mode: .p2p, onOpenSettings: onOpenP2PSettings)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private var showProgressBar: Bool {
        switch session.state {
        case .transferring, .interrupted, .completed:
            return true
        default:
            return false
        }
    }

    private var statusPill: some View {
        Text(session.state.title)
            .font(.caption.weight(.medium))
            .foregroundStyle(statusColor)
    }

    private var statusColor: Color {
        switch session.state {
        case .creating, .waitingForReceiver, .handshaking:
            .secondary
        case .transferring:
            .accentColor
        case .interrupted:
            .orange
        case .completed:
            .green
        case .revoked, .expired:
            .secondary
        case .failed:
            .red
        }
    }
}

private struct ShareActionIconButton: View {
    let systemImage: String
    let help: String
    let accessibilityLabel: String
    var tint: Color? = nil
    var disabled: Bool = false
    var tooltipAlignment: Alignment = .topTrailing
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(foregroundColor)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovering && !disabled ? Color.primary.opacity(0.12) : Color.primary.opacity(0.07))
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovering = $0 }
        .hoverTooltip(help, alignment: tooltipAlignment)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(help)
    }

    private var foregroundColor: Color {
        if disabled { return .secondary.opacity(0.45) }
        if let tint { return tint }
        return .primary
    }
}

private struct PhonePairingImage: View {
    let image: CGImage

    var body: some View {
        Image(decorative: image, scale: 1)
            .interpolation(.none)
            .resizable()
            .frame(width: 152, height: 152)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel(L10n.t("Phone connection QR code"))
    }
}

struct TrayPhoneShareView: View {
    @EnvironmentObject private var lanShareManager: LANShareManager
    @EnvironmentObject private var localization: LocalizationManager

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                pairingContent
                    .padding(16)
                    .frame(maxWidth: .infinity)
                LANIncomingBannerHost(mobileOnly: true)
            }
        }
        .id(localization.effectiveLanguageCode)
        .environment(\.locale, localization.locale)
        .frame(width: 410, height: 360)
    }

    @ViewBuilder
    private var pairingContent: some View {
        let mobile = lanShareManager.mobile
        if let peer = mobile.peerName {
            Label(peer, systemImage: "iphone")
                .font(.headline)
            Button(L10n.t("Disconnect")) { lanShareManager.stopMobileSharing() }
        } else if let url = mobile.qrURL, let image = ShareView.phoneQR(url) {
            PhonePairingImage(image: image)
            Text(L10n.t("Scan with your phone’s camera on the same local network."))
                .multilineTextAlignment(.center)
            Text(L10n.t("Phone transfers use unencrypted HTTP on this network."))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if mobile.pairing {
            ProgressView()
        } else {
            if let error = mobile.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button(L10n.t("Connect phone (QR)")) { lanShareManager.startMobileSharing(fromTray: true) }
                .buttonStyle(.borderedProminent)
        }
    }
}

private enum NoteLinkPresentation {
    static func attributedText(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        let pattern = #"(?i)(https?://|www\.)[^\s<>"'`]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return attributed
        }
        let source = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let candidate = trimmed(source.substring(with: match.range))
            guard let url = normalized(candidate) else { continue }
            let range = NSRange(location: match.range.location, length: (candidate as NSString).length)
            guard let stringRange = Range(range, in: attributed) else { continue }
            attributed[stringRange].link = url
            attributed[stringRange].swiftUI.underlineStyle = .single
            attributed[stringRange].swiftUI.foregroundColor = .accentColor
        }
        return attributed
    }

    static func safeURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private static func normalized(_ value: String) -> URL? {
        let candidate = value.lowercased().hasPrefix("www.") ? "https://\(value)" : value
        guard let url = URL(string: candidate) else { return nil }
        return safeURL(url)
    }

    private static func trimmed(_ value: String) -> String {
        var result = value
        while let last = result.last, ".,;:!?，。；：！？".contains(last) {
            result.removeLast()
        }
        for (open, close) in [("(", ")"), ("[", "]"), ("{", "}")] {
            while result.last == Character(close) {
                let candidate = String(result.dropLast())
                if candidate.filter({ $0 == Character(close) }).count
                    < candidate.filter({ $0 == Character(open) }).count {
                    break
                }
                result = candidate
            }
        }
        return result
    }
}

private struct LANQuickNotesCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @EnvironmentObject private var lanShareManager: LANShareManager

    @State private var draft = ""
    @State private var noteError: String?
    @State private var copiedNoteID: String?
    @State private var fullNote: LANNote?

    private var palette: BentoPalette { BentoPalette(colorScheme: colorScheme) }
    private var notesCount: Int { lanShareManager.notes.count }
    private var isLimitReached: Bool { notesCount >= LANNotesPolicy.maxNotes }
    private var scalarCount: Int { draft.unicodeScalars.count }
    private var canPost: Bool {
        !isLimitReached
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && scalarCount <= LANNotesPolicy.maxCharacters
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(L10n.t("Quick Notes"))
                    .font(.headline)
                Spacer(minLength: 6)
                Text("\(notesCount) / \(LANNotesPolicy.maxNotes)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isLimitReached ? .orange : .secondary)
                    .monospacedDigit()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(palette.soft, in: Capsule())
            }

            composerSection

            if let noteError {
                Label(noteError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TimelineView(.periodic(from: .now, by: 30)) { context in
                if lanShareManager.notes.isEmpty {
                    Text(L10n.t("No shared notes yet."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(lanShareManager.notes) { note in
                            noteRow(note, now: context.date)
                        }
                    }
                }
            }

            if !lanShareManager.hasConnectedLANDevices {
                Divider()
                    .overlay(palette.line)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "wifi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    Text(L10n.t("Connect another device to the same network to make notes available on it."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark ? Color(white: 0.135) : palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.line)
        )
        .sheet(item: $fullNote) { note in
            fullNoteSheet(note)
        }
    }

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(L10n.t("Write a note for devices on this network…"))
                        .font(.callout)
                        .foregroundStyle(.secondary.opacity(0.75))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $draft)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                    .frame(height: 96)
                    .disabled(isLimitReached)
                    .opacity(isLimitReached ? 0.55 : 1)
                    .onChange(of: draft) { _, newValue in
                        if newValue.unicodeScalars.count > LANNotesPolicy.maxCharacters {
                            draft = String(newValue.unicodeScalars.prefix(LANNotesPolicy.maxCharacters))
                        }
                        if noteError != nil { noteError = nil }
                    }
            }
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(colorScheme == .dark ? Color(white: 0.105) : palette.soft.opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(palette.line)
            )

            HStack(spacing: 8) {
                if isLimitReached {
                    Text(L10n.t("Note limit reached. Delete a note to post another."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("\(scalarCount) / \(LANNotesPolicy.maxCharacters)")
                        .font(.caption)
                        .foregroundStyle(scalarCount >= LANNotesPolicy.maxCharacters - 200 ? .orange : .secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 6)
                Button(L10n.t("Pin"), action: postNote)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canPost)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private func noteRow(_ note: LANNote, now: Date) -> some View {
        let isCopied = copiedNoteID == note.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(NoteLinkPresentation.attributedText(note.text))
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.openURL, OpenURLAction { url in
                        handleOpenLink(url)
                    })

                HStack(spacing: 6) {
                    Button(isCopied ? L10n.t("Copied") : L10n.t("Copy")) {
                        copyNote(note)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isCopied ? palette.green : .secondary)

                    Button {
                        if fullNote?.id == note.id { fullNote = nil }
                        lanShareManager.deleteNote(id: note.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("Delete note"))
                    .accessibilityLabel(L10n.t("Delete note"))
                }
            }

            HStack(spacing: 8) {
                Text("\(note.authorName) · \(relativeTimeString(for: note.createdAtMs, now: now))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button(L10n.t("View note")) {
                    fullNote = note
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(11)
        .background(palette.soft.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.line.opacity(0.6))
        )
    }

    private func fullNoteSheet(_ note: LANNote) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("View note"))
                    .font(.headline)
                Spacer()
                Button(L10n.t("Close")) { fullNote = nil }
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(NoteLinkPresentation.attributedText(note.text))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.openURL, OpenURLAction { url in
                        handleOpenLink(url)
                    })
            }
            Divider()
            HStack {
                Text("\(note.authorName) · \(relativeTimeString(for: note.createdAtMs, now: Date()))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(copiedNoteID == note.id ? L10n.t("Copied") : L10n.t("Copy")) {
                    copyNote(note)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 640, maxWidth: 760,
               minHeight: 360, idealHeight: 520, maxHeight: 620)
        .onExitCommand { fullNote = nil }
    }

    private func handleOpenLink(_ url: URL) -> OpenURLAction.Result {
        guard let safe = NoteLinkPresentation.safeURL(url) else { return .discarded }
        let alert = NSAlert()
        alert.messageText = L10n.t("Open")
        alert.informativeText = L10n.f(
            "Open this link in your default browser?\n\n%@",
            safe.absoluteString
        )
        alert.addButton(withTitle: L10n.t("Open"))
        alert.addButton(withTitle: L10n.t("Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(safe)
        }
        return .handled
    }

    private func postNote() {
        guard canPost else { return }
        do {
            try lanShareManager.addNote(draft)
            draft = ""
            noteError = nil
        } catch {
            noteError = error.localizedDescription
        }
    }

    private func copyNote(_ note: LANNote) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(note.text, forType: .string)
        copiedNoteID = note.id
        let id = note.id
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedNoteID == id {
                copiedNoteID = nil
            }
        }
    }

    private func relativeTimeString(for createdAtMs: Int64, now: Date) -> String {
        let created = Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1000.0)
        let elapsed = max(0, now.timeIntervalSince(created))
        if elapsed < 45 {
            return L10n.t("Just now")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: created, relativeTo: now)
    }
}

#if DEBUG
/// Guest data is deliberately separate from the local organizer's editable documents.
@MainActor
private final class SpaceGuestEntryModel: ObservableObject {
    @Published private(set) var canMove = false
    @Published var viewMode = SpaceViewMode.list

    func move(_ item: SharedSpaceGuestSession.CatalogItem, x: Double, y: Double) {
        guard canMove, let guest = session else { return }
        errorMessage = nil
        Task {
            do { _ = try await guest.move(item, x: x, y: y) }
            catch {
                if guest === session { errorMessage = L10n.t("Failed") }
            }
        }
    }

    @Published private(set) var status: String?
    @Published private(set) var snapshot: SharedSpaceGuestSession.Snapshot?
    @Published private(set) var errorMessage: String?
    @Published private(set) var statuses: [String: SpaceLiveFileStatus] = [:]
    private var session: SharedSpaceGuestSession?

    func download(_ item: SharedSpaceGuestSession.CatalogItem, queue: DownloadManager) {
        guard let guest = session, let live = statuses[item.itemId], live.isOriginalVerified else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (item.title as NSString).lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url, guest === session else { return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            errorMessage = L10n.t("File already exists")
            return
        }
        queue.enqueueSpaceFile(session: guest, itemId: item.itemId, contentVersion: live.contentVersion,
                               destination: destination)
    }

    func resume(_ item: SharedSpaceGuestSession.CatalogItem, job: DownloadJob, queue: DownloadManager) {
        guard let session, let live = statuses[item.itemId], live.isOriginalVerified,
              live.contentVersion == job.metadata["spaceVersion"] else {
            errorMessage = L10n.t("Version changed")
            return
        }
        queue.enqueueSpaceFile(session: session, itemId: item.itemId, contentVersion: live.contentVersion,
                               destination: job.destinationURL)
    }

    func leaveCanvas(queue: DownloadManager) {
        guard let guest = session else { return }
        let pending = queue.jobs.filter {
            !$0.status.isTerminal && $0.metadata["spaceID"] == guest.downloadSpaceId
        }.map(\.id)
        guard !pending.isEmpty else { stop(); return }
        // The catalog authorizes the running jobs. Keep it alive until they finish.
        let reader = self.reader
        Task {
            for id in pending { _ = await queue.waitForTerminalStatus(jobID: id) }
            reader?.cancel()
            await guest.stop()
        }
        self.reader = nil
        session = nil
        snapshot = nil
        statuses = [:]
    }
    private var reader: Task<Void, Never>?

    func connect(invitation: SharedSpaceInviteLink, name: String, pin: String) {
        guard session == nil else { return }
        guard let guest = try? SharedSpaceGuestSession(link: invitation, name: name, pin: pin) else {
            errorMessage = L10n.t("Verification failed")
            return
        }
        session = guest
        errorMessage = nil
        status = L10n.t("Checking…")
        reader = Task { [weak self] in
            do {
                await guest.setFileStatusHandler { [weak self, weak guest] _ in
                    Task { @MainActor in
                        guard let guest else { return }
                        let live = await guest.allFileStatuses()
                        if self?.session === guest { self?.statuses = live }
                    }
                }
                try await guest.runCatalog { [weak self] event in
                    await self?.receive(event, from: guest)
                }
            } catch {
                self?.receive(.ended("DISCONNECTED"), from: guest)
            }
        }
    }

    private func receive(_ event: SharedSpaceGuestSession.CatalogEvent, from guest: SharedSpaceGuestSession) {
        guard guest === session else { return }
        switch event {
        case .checking: status = L10n.t("Checking…")
        case .waitingForApproval: status = L10n.t("Waiting for recipient to accept…")
        case .admitted(let admission):
            canMove = admission.role == .member
            status = L10n.t("Loading contents…")
        case .moveResult(_, let result), .zoneResult(_, let result, _):
            if result == "denied" { errorMessage = L10n.t("Access denied") }
            if result == "conflict" { errorMessage = L10n.t("Version changed") }
        case .snapshot(let value):
            if snapshot == nil { viewMode = value.preferredView }
            status = nil
            snapshot = value
        case .ended(let code):
            session = nil
            reader = nil
            snapshot = nil
            status = nil
            switch code {
            case "SPACE_ACCESS_DENIED": errorMessage = L10n.t("Access denied")
            case "SPACE_EXPIRED", "SPACE_NOT_FOUND": errorMessage = L10n.t("Link not found or has expired.")
            case "SPACE_PAUSED": errorMessage = L10n.t("Paused")
            case "SPACE_CLOSED", "SPACE_SAVED": errorMessage = L10n.t("Session closed by server.")
            case "ORGANIZER_OFFLINE": errorMessage = L10n.t("Organizer offline")
            case "CHANNEL_FAILED": errorMessage = L10n.t("Failed to load contents")
            default: errorMessage = L10n.t("Connection to the signaling server was interrupted.")
            }
        }
    }

    func stop() {
        let guest = session
        session = nil
        reader?.cancel()
        reader = nil
        status = nil
        snapshot = nil
        errorMessage = nil
        if let guest { Task { await guest.stop() } }
    }
}

private struct SpaceGuestEntry: View {
    let invitation: SharedSpaceInviteLink
    @ObservedObject var downloads: DownloadManager
    let dismiss: () -> Void
    @StateObject private var model = SpaceGuestEntryModel()
    @State private var name = ""
    @State private var pin = ""

    private var valid: Bool {
        pin.utf8.count == 4 && pin.utf8.allSatisfy { (48...57).contains($0) }
            && (try? SharedSpaceValidator.validateDeviceName(name)) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.t("Shared Spaces"), systemImage: "person.2")
                Text(verbatim: invitation.spaceId).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(model.snapshot == nil ? L10n.t("Cancel") : L10n.t("Disconnect")) {
                    model.stop()
                    pin = ""
                    dismiss()
                }
            }
            if let catalog = model.snapshot {
                let boardAvailable = !catalog.items.isEmpty && catalog.items.allSatisfy(SpaceGuestCard.supports)
                HStack {
                    Text(verbatim: catalog.title).font(.headline)
                    Spacer()
                    if boardAvailable {
                        Picker("", selection: $model.viewMode) {
                            Text(L10n.t("List")).tag(SpaceViewMode.list)
                            Text(L10n.t("Board")).tag(SpaceViewMode.board)
                        }.pickerStyle(.segmented).fixedSize()
                    }
                }
                if let error = model.errorMessage { Text(error).foregroundStyle(.orange) }
                if catalog.items.isEmpty {
                    Text(L10n.t("Folder is empty")).foregroundStyle(.secondary)
                }
                if boardAvailable && model.viewMode == .board {
                    let left = min(0, catalog.items.compactMap(\.boardX).min() ?? 0)
                    let top = min(0, catalog.items.compactMap(\.boardY).min() ?? 0)
                    ScrollView([.horizontal, .vertical]) {
                        ZStack(alignment: .topLeading) {
                            ForEach(catalog.items, id: \.itemId) { item in
                                SpaceGuestCard(item: item, canMove: model.canMove, move: model.move, controls: AnyView(controls(item)))
                                    .padding(.leading, (item.boardX ?? 0) - left)
                                    .padding(.top, (item.boardY ?? 0) - top)
                                    .zIndex(Double(item.boardZIndex ?? 0))
                            }
                        }
                        .padding(40)
                        .frame(minWidth: 740, minHeight: 380, alignment: .topLeading)
                    }
                    .frame(height: 380)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(catalog.items, id: \.itemId) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Image(systemName: icon(item.kind))
                                    controls(item)
                                    Text(verbatim: item.title).fontWeight(.medium).lineLimit(2)
                                    Spacer()
                                    if let size = item.fileSizeBytes {
                                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                if let owner = item.ownerDisplayName {
                                    Text(verbatim: owner).font(.caption).foregroundStyle(.secondary)
                                }
                                if let text = item.noteText ?? item.linkUrl {
                                    Text(verbatim: text).textSelection(.enabled)
                                }
                            }
                            Divider()
                        }
                    }
                }
            } else if let status = model.status {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status)
                }
            } else {
                TextField(L10n.t("Name"), text: $name)
                SecureField(L10n.t("Password") + " (PIN)", text: $pin)
                if let error = model.errorMessage {
                    Text(error).foregroundStyle(.orange)
                }
                Button(L10n.t("Connect")) {
                    model.connect(invitation: invitation, name: name, pin: pin)
                    pin = ""
                }
                .disabled(!valid)
            }
        }
        .onDisappear {
            pin = ""
            model.leaveCanvas(queue: downloads)
        }
    }

    @ViewBuilder
    private func controls(_ item: SharedSpaceGuestSession.CatalogItem) -> some View {
        if item.kind == .file {
            if let job = downloads.jobs.last(where: {
                $0.metadata["spaceID"] == invitation.spaceId && $0.metadata["spaceItem"] == item.itemId
            }), !job.status.isTerminal {
                HStack {
                    if let speed = job.speed, speed.isFinite, speed > 0 {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s")
                    }
                    if let total = job.totalBytes, total > 0 {
                        ProgressView(value: Double(job.bytesDownloaded), total: Double(total))
                    }
                    if job.status == .paused {
                        Button(L10n.t("Resume")) { model.resume(item, job: job, queue: downloads) }
                            .disabled(model.statuses[item.itemId]?.isOriginalVerified != true)
                    } else if downloads.canPause(job) {
                        Button(L10n.t("Pause")) { Task { await downloads.pause(jobID: job.id) } }
                    }
                    Button(L10n.t("Cancel")) { Task { await downloads.cancel(jobID: job.id) } }
                }
            } else {
                if let last = downloads.jobs.last(where: {
                    $0.metadata["spaceID"] == invitation.spaceId && $0.metadata["spaceItem"] == item.itemId &&
                        $0.metadata["spaceVersion"] == model.statuses[item.itemId]?.contentVersion
                }) {
                    if last.status == .completed { Image(systemName: "checkmark.circle") }
                    if last.status == .failed { Text(last.errorMessage ?? L10n.t("Failed")).foregroundStyle(.orange) }
                }
                Button(L10n.t("Download")) { model.download(item, queue: downloads) }
                    .disabled(model.statuses[item.itemId]?.isOriginalVerified != true)
            }
        }
    }

    private func icon(_ kind: SpaceItemKind) -> String {
        switch kind {
        case .file, .reference: "doc"
        case .folder: "folder"
        case .note: "note.text"
        case .link: "link"
        }
    }
}

private struct SpaceGuestCard: View {
    typealias Item = SharedSpaceGuestSession.CatalogItem
    let item: Item
    let canMove: Bool
    let move: (Item, Double, Double) -> Void
    let controls: AnyView
    @GestureState private var translation = CGSize.zero

    // Keep unpositioned or unusually large remote layouts accessible in the list.
    nonisolated static func supports(_ item: Item) -> Bool {
        guard let x = item.boardX, let y = item.boardY, let w = item.boardWidth,
              let h = item.boardHeight else { return false }
        return abs(x) <= 100_000 && abs(y) <= 100_000 && w <= 4096 && h <= 4096
    }

    var body: some View {
        let movable = canMove && item.zoneId == nil && item.itemRevision != nil && item.accessGeneration != nil
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: item.title).fontWeight(.medium).lineLimit(2)
            if let owner = item.ownerDisplayName {
                Text(verbatim: owner).font(.caption).foregroundStyle(.secondary)
            }
            if let text = item.noteText ?? item.linkUrl { Text(verbatim: text).lineLimit(4) }
            controls
        }
        .padding(10)
        .frame(width: CGFloat(item.boardWidth ?? 0), height: CGFloat(item.boardHeight ?? 0), alignment: .topLeading)
        .clipped()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .offset(translation)
        .gesture(DragGesture(coordinateSpace: .global)
            .updating($translation) { value, state, _ in state = value.translation }
            .onEnded { value in
                guard movable, let x = item.boardX, let y = item.boardY else { return }
                move(item, x + value.translation.width, y + value.translation.height)
            }, including: movable ? .all : .none)
    }
}
#endif
