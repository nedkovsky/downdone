import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var lanShareManager: LANShareManager
    @EnvironmentObject private var previewService: PreviewService
    @EnvironmentObject private var updater: AppUpdater
    @EnvironmentObject private var localization: LocalizationManager

    @State private var hostWindow: NSWindow?
    @State private var savedNormalWidth: CGFloat = 920
    @State private var savedNormalHeight: CGFloat = 600
    @State private var rememberCloseChoice = false

    private static let miniThresholdWidth: CGFloat = 740
    private static let miniTargetWidth: CGFloat = 380
    private static let miniTargetHeight: CGFloat = 410
    private static let appLogoUIImage: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppLogoUI", withExtension: "png") {
            return NSImage(contentsOf: url)
        }
        return NSImage(named: "AppLogoUI")
    }()

    private var palette: BentoPalette {
        BentoPalette(colorScheme: colorScheme)
    }

    private var hasPhoneRequest: Bool {
        lanShareManager.incoming?.offer.os == "mobile"
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
            let isMini = geo.size.width < Self.miniThresholdWidth
            let dimWorkspace = hasPhoneRequest && !appModel.showingLinkSheet

            VStack(spacing: 0) {
                headerBar(isMini: isMini)
                    .zIndex(1)

                if let pending = downloads.pendingPostDownloadAction {
                    PostDownloadCountdownBanner(
                        pending: pending,
                        palette: palette,
                        onRunNow: { downloads.executePendingPostDownloadActionNow() },
                        onCancel: { downloads.cancelPendingPostDownloadAction(disarmSleep: true) }
                    )
                    .zIndex(3)
                } else if let powerError = downloads.postDownloadActionError {
                    PostDownloadErrorBanner(
                        message: powerError,
                        palette: palette,
                        onDismiss: { downloads.postDownloadActionError = nil }
                    )
                    .zIndex(3)
                }

                if !appModel.showingLinkSheet {
                    LANIncomingBannerHost()
                        .zIndex(2)
                }

                Group {
                    if appModel.activeRoute == .home {
                        BentoHomeView(isMini: isMini)
                    } else {
                        internalScreenContainer(isMini: isMini)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(dimWorkspace ? (appModel.activeRoute == .share ? 0.82 : 0.45) : 1)
            }
            .id(localization.effectiveLanguageCode)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
            .onChange(of: geo.size) { _, newSize in
                if newSize.width >= Self.miniThresholdWidth {
                    savedNormalWidth = newSize.width
                    savedNormalHeight = newSize.height
                }
            }
            .sheet(isPresented: $appModel.showingComponentSetupPrompt) {
                ComponentSetupSheet(installer: appModel.componentInstaller)
                    .environmentObject(appModel)
                    .environmentObject(localization)
                    .environment(\.locale, localization.locale)
            }
            .alert(
                L10n.t("Use DownDone for .torrent files?"),
                isPresented: $appModel.showingTorrentAssociationPrompt
            ) {
                Button(L10n.t("Set as Default")) {
                    Task {
                        try? await TorrentAssociationManager.shared.setAsDefaultTorrentHandler()
                        appModel.dismissTorrentAssociationPrompt(dontAskAgain: false)
                    }
                }
                Button(L10n.t("Not Now"), role: .cancel) {
                    appModel.dismissTorrentAssociationPrompt(dontAskAgain: false)
                }
                Button(L10n.t("Don't Ask Again")) {
                    appModel.dismissTorrentAssociationPrompt(dontAskAgain: true)
                }
            } message: {
                Text(L10n.t("Double-clicking a .torrent file in Finder will open it directly in DownDone."))
            }
        }
        .background(
            BentoWindowAccessor(backgroundColor: palette.canvasNSColor) { window in
                if let tray = AppTrayController.shared {
                    let model = appModel
                    tray.attachWindow(window)
                    tray.lanShareManager = lanShareManager
                    tray.downloadManager = downloads
                    tray.onClosePromptRequested = { [weak model] in
                        model?.showingClosePrompt = true
                    }
                    tray.onOpenURLs = { [weak model] urls in
                        model?.handleIncomingURLs(urls)
                    }
                }
                if hostWindow !== window {
                    DispatchQueue.main.async {
                        hostWindow = window
                    }
                }
            }
        )
        .background(
            Color.clear
                .sheet(isPresented: $appModel.showingClosePrompt) {
                    CloseConfirmationSheet(
                        rememberChoice: $rememberCloseChoice,
                        onCancel: {
                            appModel.showingClosePrompt = false
                        },
                        onQuit: {
                            if rememberCloseChoice {
                                appModel.closeBehavior = .quit
                            }
                            appModel.showingClosePrompt = false
                            AppTrayController.shared?.quitCompletely()
                        },
                        onHideToMenuBar: {
                            if rememberCloseChoice {
                                appModel.closeBehavior = .minimizeToTray
                            }
                            appModel.showingClosePrompt = false
                            DispatchQueue.main.async {
                                AppTrayController.shared?.hideToMenuBar()
                            }
                        }
                    )
                    .id(localization.effectiveLanguageCode)
                    .environmentObject(localization)
                    .environment(\.locale, localization.locale)
                }
        )
        .onChange(of: appModel.showingClosePrompt) { _, isPresented in
            if isPresented {
                rememberCloseChoice = false
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            AppTrayController.shared?.downloadManager = downloads
            downloads.onPostDownloadQuit = {
                if let tray = AppTrayController.shared {
                    tray.quitCompletely()
                } else {
                    NSApp.terminate(nil)
                }
            }
            appModel.startInBackground {
                updater.start()
            }
        }
        .onChange(of: appModel.activeRoute, initial: true) { _, route in
            appModel.lanShareManager.setSharingVisible(route == .share, browsingFromHome: route == .home)
        }
        .onDisappear {
            appModel.lanShareManager.setSharingVisible(false)
        }
        .onOpenURL { url in
            showMainWindowForIncomingURL()
            appModel.handleIncomingURLs([url])
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL, url.pathExtension.lowercased() == "torrent" else {
                    return
                }
                Task { @MainActor in
                    appModel.openTorrentFile(url)
                }
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            downloads.cancelAllImmediately()
            appModel.shareManager.shutdownAll()
            appModel.torrentShareManager.shutdownAll()
            appModel.lanShareManager.shutdown()
        }
        .sheet(isPresented: $appModel.showingLinkSheet) {
            VStack(spacing: 0) {
                LANIncomingBannerHost()
                    .zIndex(1)
                LinkDownloadSheet(
                    registry: appModel.registry,
                    initialURLString: appModel.linkSheetSeedText,
                    initialTorrentURL: appModel.linkSheetSeedFileURL
                )
                .id("\(appModel.linkSheetRevision.uuidString)-\(localization.effectiveLanguageCode)")
                .environmentObject(appModel)
                .environmentObject(downloads)
                .environmentObject(localization)
                .environment(\.locale, localization.locale)
                .opacity(hasPhoneRequest ? 0.45 : 1)
            }
        }

            if previewService.isPresented {
                CloudPreviewView {
                    hostWindow?.toggleFullScreen(nil)
                }
                .environmentObject(previewService)
                .environmentObject(localization)
                .environment(\.locale, localization.locale)
                .zIndex(100)
                .transition(.opacity)
            }
        }
    }

    // MARK: - Top Bento Header

    private func headerBar(isMini: Bool) -> some View {
        ZStack {
            if !isMini {
                headerTitleView(isMini: false)
                    .frame(maxWidth: 360)
            }

            HStack(spacing: 6) {
                // Spacing for macOS traffic-light window controls.
                Color.clear
                    .frame(width: 72, height: 1)

                if appModel.canGoBack {
                    BentoHeaderButton(
                        palette: palette,
                        help: appModel.backButtonTitle,
                        isActive: false
                    ) {
                        appModel.goBack()
                    } content: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                            if !isMini {
                                Text(appModel.backButtonTitle)
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                        }
                    }
                }

                if isMini {
                    headerTitleView(isMini: true)
                }

                Spacer(minLength: 4)

                HStack(spacing: isMini ? 2 : 4) {
                    BentoPowerMenuButton(
                        preventSleep: $downloads.preventSleepDuringDownloads,
                        sleepAfterDownloads: $downloads.sleepAfterDownloads,
                        quitAfterDownloads: $downloads.quitAfterDownloads,
                        isActivelyPreventingSleep: downloads.isSleepPrevented,
                        isMini: isMini,
                        palette: palette,
                        help: powerMenuHelpText
                    )

                    BentoHeaderButton(
                        palette: palette,
                        help: (updater.hasAvailableUpdate || !appModel.availableComponentUpdates.isEmpty)
                            ? L10n.t("Settings · Update Available")
                            : L10n.t("Settings"),
                        isActive: appModel.activeRoute == .settings
                    ) {
                        if appModel.activeRoute == .settings {
                            appModel.goBack()
                        } else {
                            appModel.navigate(to: .settings)
                        }
                    } content: {
                        Image(systemName: "gearshape")
                            .font(.system(size: isMini ? 13 : 14, weight: .medium))
                            .overlay(alignment: .topTrailing) {
                                if updater.hasAvailableUpdate || !appModel.availableComponentUpdates.isEmpty {
                                    Circle()
                                        .fill(Color(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255))
                                        .frame(width: 6, height: 6)
                                        .offset(x: 3, y: -2)
                                }
                            }
                    }

                    BentoHeaderButton(
                        palette: palette,
                        help: isMini ? L10n.t("Normal Mode") : L10n.t("Mini Mode"),
                        isActive: false
                    ) {
                        toggleMiniMode(currentlyMini: isMini)
                    } content: {
                        Image(systemName: isMini ? "arrow.up.left.and.arrow.down.right" : "rectangle.inset.bottomright.filled")
                            .font(.system(size: isMini ? 13 : 14, weight: .medium))
                    }
                }
            }
            .padding(.trailing, isMini ? 8 : 9)
        }
        .frame(height: 32)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func headerTitleView(isMini: Bool) -> some View {
        HStack(spacing: isMini ? 5 : 6) {
            if appModel.activeRoute == .home, let logo = Self.appLogoUIImage {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: isMini ? 16 : 18, height: isMini ? 16 : 18)
                    .accessibilityHidden(true)
            }

            Text(appModel.currentRouteTitle)
                .font(.system(size: isMini ? 12 : 13, weight: .semibold))
                .foregroundStyle(palette.headerText)
                .lineLimit(1)
                .truncationMode(isMini ? .tail : .middle)
        }
    }

    private var powerMenuHelpText: String {
        var active: [String] = []
        if downloads.preventSleepDuringDownloads {
            active.append(L10n.t("Keep Mac awake"))
        }
        if downloads.sleepAfterDownloads {
            active.append(L10n.t("Put Mac to sleep"))
        }
        if downloads.quitAfterDownloads {
            active.append(L10n.t("Quit DownDone"))
        }
        if active.isEmpty {
            return L10n.t("Power and post-download actions")
        }
        return L10n.f("Power: %@", active.joined(separator: " · "))
    }

    private func showMainWindowForIncomingURL() {
        if let tray = AppTrayController.shared {
            tray.showMainWindow()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            hostWindow?.deminiaturize(nil)
            hostWindow?.makeKeyAndOrderFront(nil)
        }
    }

    private func toggleMiniMode(currentlyMini: Bool) {
        guard let window = hostWindow ?? NSApp.keyWindow else { return }
        let currentFrame = window.frame
        let targetWidth: CGFloat = currentlyMini
            ? max(savedNormalWidth, 900)
            : Self.miniTargetWidth
        let targetHeight: CGFloat = currentlyMini
            ? max(savedNormalHeight, 560)
            : Self.miniTargetHeight

        var nextFrame = currentFrame
        nextFrame.origin.y = currentFrame.maxY - targetHeight
        nextFrame.size.width = targetWidth
        nextFrame.size.height = targetHeight

        if let screenFrame = window.screen?.visibleFrame {
            if nextFrame.maxX > screenFrame.maxX {
                nextFrame.origin.x = max(screenFrame.minX, screenFrame.maxX - nextFrame.width)
            }
            if nextFrame.minY < screenFrame.minY {
                nextFrame.origin.y = screenFrame.minY
            }
        }

        window.setFrame(nextFrame, display: true, animate: true)
    }

    // MARK: - Internal screens container

    private func internalScreenContainer(isMini: Bool) -> some View {
        let radius: CGFloat = isMini ? BentoPalette.miniCardRadius : BentoPalette.cardRadius
        return detailView(isMini: isMini)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if downloads.hasOngoingJobs, appModel.activeRoute != .activeDownloads {
                    DownloadBottomBar(downloads: downloads) {
                        appModel.goHome()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.card)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .padding(.horizontal, BentoPalette.gridGap)
            .padding(.bottom, BentoPalette.gridGap)
    }

    @ViewBuilder
    private func detailView(isMini: Bool) -> some View {
        switch appModel.activeRoute {
        case .home:
            BentoHomeView(isMini: isMini)
        case .storages:
            AllStoragesView(isCompact: isMini)
        case .localFiles:
            LocalFilesView()
        case .storage(let id):
            if let connection = appModel.storageConnection(forID: id) {
                StorageBrowserView(
                    viewModel: appModel.browser(for: connection),
                    onOpenSettings: { appModel.navigate(to: .settings) }
                )
            } else {
                ContentUnavailableView {
                    Label(L10n.t("Storage Unavailable"), systemImage: "externaldrive.badge.questionmark")
                } description: {
                    Text(L10n.t("The connection was removed or has not been loaded yet."))
                } actions: {
                    Button(L10n.t("All Storages")) {
                        appModel.navigate(to: .storages)
                    }
                }
            }
        case .activeDownloads:
            ActiveDownloadsView()
        case .completedDownloads:
            CompletedDownloadsView(isCompact: isMini)
        case .share:
            ShareView(isCompact: isMini)
        case .addStorage:
            AddStorageView()
        case .settings:
            ConnectionsView(isCompact: isMini)
        }
    }
}

struct LANIncomingBannerHost: View {
    @EnvironmentObject private var lanShareManager: LANShareManager
    var mobileOnly = false

    var body: some View {
        let waiting = lanShareManager.acceptedWaitingTransfers.filter { !mobileOnly || $0.isMobile }
        let incoming = lanShareManager.incoming.flatMap { request in
            !mobileOnly || request.offer.os == "mobile" ? request : nil
        }
        let recent = lanShareManager.completedIncoming.flatMap { transfer in
            !mobileOnly || transfer.isMobile ? transfer : nil
        }
        if incoming != nil || recent != nil || !waiting.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let request = incoming {
                    LANIncomingBanner(
                        request: request,
                        onAccept: { destination, remember in
                            lanShareManager.accept(request.id, destination: destination, remember: remember)
                        },
                        onDecline: { lanShareManager.decline(request.id) }
                    )
                    .id(request.id)
                } else if let received = recent, let url = received.deliveredURL {
                    receivedStrip(received, url: url)
                }

                if !waiting.isEmpty {
                    waitingStrip(waiting)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .opacity(lanShareManager.incoming?.offer.os == "mobile" ? 0.45 : 1)
                }
            }
        }
    }

    private func receivedStrip(_ transfer: LANTransferItem, url: URL) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.f("Received from %@", transfer.peerName))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(url.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path)
            }
            Spacer(minLength: 0)
            Button(L10n.t("Open Folder")) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .buttonStyle(.borderedProminent)
            Button {
                lanShareManager.dismissCompletedIncoming(transfer.id)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.t("Close"))
        }
        .padding(12)
        .background(.green.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(.green.opacity(0.45)).frame(height: 1).allowsHitTesting(false)
        }
    }

    private func waitingStrip(_ transfers: [LANTransferItem]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 16) {
                ForEach(transfers) { transfer in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("Waiting for sender…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(transfer.peerName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: 230, alignment: .leading)

                        Button {
                            lanShareManager.cancel(transfer.id)
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(L10n.t("Cancel"))
                        .accessibilityLabel(L10n.t("Cancel"))
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 40)
        .padding(.horizontal, 12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    }
}

private struct LANIncomingBanner: View {
    let request: LANIncomingRequest
    let onAccept: (URL, Bool) -> Void
    let onDecline: () -> Void

    @State private var destination = LinkDownloadViewModel.defaultDestination
    @State private var showingFolderPicker = false

    private var isPhone: Bool { request.offer.os == "mobile" }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(ceil(request.expiresAt.timeIntervalSince(context.date))))
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isPhone ? "iphone" : "desktopcomputer")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.f("Accept files from %@?", request.offer.senderName))
                            .font(.callout.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        HStack(spacing: 5) {
                            Text(L10n.plural("%lld files", count: request.offer.fileCount, defaultOne: "%lld file", defaultOther: "%lld files"))
                            Text("·")
                            Text(FileSizeFormatter.string(for: Int64(clamping: request.offer.totalBytes)))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    P2PRouteBadge(route: .lan)
                    Spacer(minLength: 4)
                    Text(L10n.f("Request expires in %lld s", seconds))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        fileDestination
                        Spacer(minLength: 6)
                        decisionButtons(seconds: seconds)
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        fileDestination
                        decisionButtons(seconds: seconds)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.green.opacity(0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(.green.opacity(0.45)).frame(height: 1).allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
            if case let .success(folder) = result { destination = folder }
        }
    }

    private var fileDestination: some View {
        HStack(spacing: 6) {
            Text(request.offer.shareName)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(request.offer.shareName)
                .layoutPriority(1)
            Image(systemName: "arrow.right").accessibilityHidden(true)
            Label(destination.path, systemImage: "folder")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(destination.path)
            Button {
                showingFolderPicker = true
            } label: {
                Image(systemName: "folder.badge.gearshape")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("Choose Download Folder"))
            .accessibilityLabel(L10n.t("Choose Download Folder"))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func decisionButtons(seconds: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                rememberButton(seconds: seconds)
                primaryDecisionButtons(seconds: seconds)
            }
            .fixedSize()
            VStack(alignment: .trailing, spacing: 7) {
                rememberButton(seconds: seconds)
                primaryDecisionButtons(seconds: seconds)
            }
        }
    }

    @ViewBuilder
    private func rememberButton(seconds: Int) -> some View {
        if isPhone || request.offer.deviceKey != nil {
            Button(isPhone ? L10n.t("Auto-accept until disconnected") : L10n.t("Always Accept")) {
                onAccept(destination, true)
            }
            .buttonStyle(.bordered)
            .disabled(seconds == 0)
        }
    }

    private func primaryDecisionButtons(seconds: Int) -> some View {
        HStack(spacing: 7) {
            Button(L10n.t("Decline"), action: onDecline).buttonStyle(.bordered)
            Button(L10n.t("Accept")) { onAccept(destination, false) }
                .buttonStyle(.borderedProminent)
                .disabled(seconds == 0)
        }
        .fixedSize()
    }
}

private struct BentoPowerMenuButton: View {
    @Binding var preventSleep: Bool
    @Binding var sleepAfterDownloads: Bool
    @Binding var quitAfterDownloads: Bool
    let isActivelyPreventingSleep: Bool
    let isMini: Bool
    let palette: BentoPalette
    let help: String

    @State private var isHovering = false
    @State private var isMenuOpen = false

    private static let sleepAccent = Color(red: 0x5E / 255, green: 0x5C / 255, blue: 0xE6 / 255)
    private static let quitAccent = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255)

    private var activeTint: Color? {
        if sleepAfterDownloads { return Self.sleepAccent }
        if quitAfterDownloads { return Self.quitAccent }
        if preventSleep { return palette.orange }
        return nil
    }

    private var activeIcon: String {
        if sleepAfterDownloads { return "moon.zzz.fill" }
        if quitAfterDownloads { return "power" }
        if preventSleep { return "cup.and.heat.waves.fill" }
        return "cup.and.saucer"
    }

    private var activeLabel: String {
        if sleepAfterDownloads { return L10n.t("Sleep after") }
        if quitAfterDownloads { return L10n.t("Quit after") }
        if preventSleep { return L10n.t("Keep Mac awake") }
        return L10n.t("Power")
    }

    var body: some View {
        let tint = activeTint
        let fg = tint ?? palette.headerText.opacity((isHovering || isMenuOpen) ? 0.85 : 0.65)
        Button {
            isMenuOpen.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: activeIcon)
                    .font(.system(size: isMini ? 12.5 : 13, weight: .medium))
                    .foregroundStyle(fg)

                if !isMini {
                    Text(activeLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(fg)
                        .lineLimit(1)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(fg.opacity(0.8))
            }
            .padding(.horizontal, isMini ? 7 : 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(backgroundColor))
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(Text(L10n.t("Power and post-download actions")))
        .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("During downloads"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)

                    powerToggleRow(
                        icon: preventSleep ? "cup.and.heat.waves.fill" : "cup.and.saucer",
                        iconColor: preventSleep ? palette.orange : .secondary,
                        title: L10n.t("Keep Mac awake"),
                        subtitle: L10n.t("Prevent sleep while downloads are active"),
                        isOn: $preventSleep
                    )
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("After all downloads finish"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)

                    powerToggleRow(
                        icon: "moon.zzz.fill",
                        iconColor: sleepAfterDownloads ? Self.sleepAccent : .secondary,
                        title: L10n.t("Put Mac to sleep"),
                        subtitle: L10n.t("Once, after the current queue finishes"),
                        isOn: $sleepAfterDownloads
                    )

                    powerToggleRow(
                        icon: "power",
                        iconColor: quitAfterDownloads ? Self.quitAccent : .secondary,
                        title: L10n.t("Quit DownDone"),
                        subtitle: L10n.t("Close the app completely"),
                        isOn: $quitAfterDownloads
                    )
                }
            }
            .padding(12)
            .frame(width: 280)
        }
    }

    private func powerToggleRow(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            isOn.wrappedValue.toggle()
        }
    }

    private var backgroundColor: Color {
        if let tint = activeTint {
            let isStrong = sleepAfterDownloads || quitAfterDownloads || isActivelyPreventingSleep
            let base: Double = isStrong ? 0.22 : 0.14
            return tint.opacity((isHovering || isMenuOpen) ? base + 0.06 : base)
        }
        return (isHovering || isMenuOpen) ? palette.headerHover : Color.clear
    }

    private var borderColor: Color {
        guard let tint = activeTint else { return Color.clear }
        let isStrong = sleepAfterDownloads || quitAfterDownloads || isActivelyPreventingSleep
        return tint.opacity(isStrong ? 0.55 : 0.30)
    }
}

private struct PostDownloadCountdownBanner: View {
    let pending: PendingPostDownloadAction
    let palette: BentoPalette
    let onRunNow: () -> Void
    let onCancel: () -> Void

    private var iconName: String {
        switch pending.action {
        case .sleep, .sleepAndQuit: "moon.zzz.fill"
        case .quit: "power"
        }
    }

    private var tint: Color {
        switch pending.action {
        case .sleep, .sleepAndQuit: Color(red: 0x5E / 255, green: 0x5C / 255, blue: 0xE6 / 255)
        case .quit: Color(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255)
        }
    }

    private var messageText: String {
        switch pending.action {
        case .sleep:
            L10n.f("All downloads finished. Putting Mac to sleep in %d s…", pending.secondsRemaining)
        case .quit:
            L10n.f("All downloads finished. Quitting DownDone in %d s…", pending.secondsRemaining)
        case .sleepAndQuit:
            L10n.f("All downloads finished. Sleeping and quitting in %d s…", pending.secondsRemaining)
        }
    }

    private var runNowTitle: String {
        switch pending.action {
        case .sleep: L10n.t("Sleep now")
        case .quit: L10n.t("Quit now")
        case .sleepAndQuit: L10n.t("Sleep & Quit")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)

            Text(messageText)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .monospacedDigit()
                .lineLimit(2)

            Spacer(minLength: 8)

            Button(runNowTitle, action: onRunNow)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

            Button(L10n.t("Cancel"), action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.4), lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

private struct PostDownloadErrorBanner: View {
    let message: String
    let palette: BentoPalette
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.orange)

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(2)

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.muted)
            .accessibilityLabel(Text(L10n.t("Dismiss")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.orange.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.orange.opacity(0.38), lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

private struct BentoHeaderButton<Content: View>: View {
    let palette: BentoPalette
    let help: String
    let isActive: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            content()
                .foregroundStyle(isActive ? palette.ink : palette.headerText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill((isHovering || isActive) ? palette.headerHover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

private struct ComponentSetupSheet: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var installer: ComponentInstaller

    private var relevantComponents: [ComponentStatus] {
        appModel.components.filter { status in
            ComponentInstaller.isDownloadable(status.id)
                && (!status.isAvailable || installer.progress[status.id] != nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Download Components"))
                        .font(.headline)
                    Text(L10n.t("Some optional download components are not installed yet. Download them now to enable cloud, video, and audio downloads."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(relevantComponents, id: \.id.rawValue) { status in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(status.displayName)
                                .font(.callout.weight(.medium))
                            Spacer()
                            if let progress = installer.progress[status.id] {
                                Text(progress.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if status.isAvailable {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Text(L10n.t("Not found"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let progress = installer.progress[status.id], progress.running {
                            ProgressView(value: progress.fraction)
                                .progressViewStyle(.linear)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                }
            }

            if !appModel.isAria2Available {
                Text(L10n.t("For direct HTTP and BitTorrent downloads, install aria2 via Homebrew (brew install aria2) or choose an executable in Settings → Components."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button(L10n.t("Don't Ask Again")) {
                    appModel.dismissComponentSetupPrompt(dontAskAgain: true)
                }
                .disabled(installer.isBusy)

                Spacer()

                Button(L10n.t("Later")) {
                    appModel.dismissComponentSetupPrompt(dontAskAgain: false)
                }
                .disabled(installer.isBusy)

                Button(L10n.t("Download Components")) {
                    Task { await appModel.downloadMissingComponents() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(installer.isBusy || appModel.missingDownloadableComponents.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(installer.isBusy)
        .onDisappear {
            appModel.scheduleTorrentAssociationPromptIfNeeded()
        }
    }
}

private struct CloseConfirmationSheet: View {
    @Binding var rememberChoice: Bool
    let onCancel: () -> Void
    let onQuit: () -> Void
    let onHideToMenuBar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Close DownDone?"))
                        .font(.headline)
                    Text(L10n.t("Keep DownDone running in the menu bar so downloads and transfers can continue, or quit completely?"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle(L10n.t("Remember my choice"), isOn: $rememberChoice)
                .toggleStyle(.checkbox)

            HStack(spacing: 8) {
                Button(L10n.t("Cancel"), role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.t("Quit"), role: .destructive, action: onQuit)

                Button(L10n.t("Hide to Menu Bar"), action: onHideToMenuBar)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            rememberChoice = false
        }
    }
}

struct PlaceholderView: View {
    let destination: SidebarDestination

    var body: some View {
        ContentUnavailableView {
            Label(destination.title, systemImage: destination.systemImage)
        } description: {
            Text(L10n.t("This section will be available in a future update."))
        }
        .navigationTitle(destination.title)
    }
}
