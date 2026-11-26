import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var updater: AppUpdater
    @EnvironmentObject private var localization: LocalizationManager

    @State private var hostWindow: NSWindow?
    @State private var savedNormalWidth: CGFloat = 920
    @State private var savedNormalHeight: CGFloat = 600

    private static let miniThresholdWidth: CGFloat = 740
    private static let miniTargetWidth: CGFloat = 380
    private static let miniTargetHeight: CGFloat = 410

    private var palette: BentoPalette {
        BentoPalette(colorScheme: colorScheme)
    }

    var body: some View {
        GeometryReader { geo in
            let isMini = geo.size.width < Self.miniThresholdWidth

            VStack(spacing: 0) {
                headerBar(isMini: isMini)
                    .zIndex(1)

                Group {
                    if appModel.activeRoute == .home {
                        BentoHomeView(isMini: isMini)
                    } else {
                        internalScreenContainer(isMini: isMini)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        }
        .background(
            BentoWindowAccessor(backgroundColor: palette.canvasNSColor) { window in
                if hostWindow !== window {
                    DispatchQueue.main.async {
                        hostWindow = window
                    }
                }
            }
        )
        .ignoresSafeArea(.container, edges: .top)
        .task {
            await appModel.start()
            updater.start()
        }
        .onOpenURL { url in
            NSApp.activate(ignoringOtherApps: true)
            hostWindow?.deminiaturize(nil)
            hostWindow?.makeKeyAndOrderFront(nil)
            if P2PShareLink.isShareURL(url) {
                appModel.openP2PShareLink(url)
            } else if url.isFileURL, url.pathExtension.lowercased() == "torrent" {
                appModel.openTorrentFile(url)
            }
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
        }
        .sheet(isPresented: $appModel.showingLinkSheet) {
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
        }
    }

    // MARK: - Top Bento Header

    private func headerBar(isMini: Bool) -> some View {
        ZStack {
            if !isMini {
                Text(appModel.currentRouteTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.headerText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 360)
            }

            HStack(spacing: 6) {
                // Spacing for macOS traffic-light window controls.
                Color.clear
                    .frame(width: 72, height: 1)

                if appModel.canGoBack {
                    BentoHeaderButton(
                        palette: palette,
                        help: L10n.t("Back"),
                        isActive: false
                    ) {
                        appModel.goBack()
                    } content: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                            if !isMini {
                                Text(L10n.t("Back"))
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                        }
                    }
                }

                if isMini {
                    Text(appModel.currentRouteTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.headerText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                HStack(spacing: isMini ? 2 : 4) {
                    BentoSleepToggleButton(
                        isEnabled: downloads.preventSleepDuringDownloads,
                        isActivelyPreventing: downloads.isSleepPrevented,
                        isMini: isMini,
                        palette: palette,
                        help: sleepToggleHelpText
                    ) {
                        downloads.preventSleepDuringDownloads.toggle()
                    }

                    BentoHeaderButton(
                        palette: palette,
                        help: updater.hasAvailableUpdate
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
                                if updater.hasAvailableUpdate {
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

    private var sleepToggleHelpText: String {
        if downloads.preventSleepDuringDownloads {
            return L10n.t("Your computer will stay awake while downloads are in progress. Click to disable.")
        }
        return L10n.t("Enable to prevent your computer from sleeping while downloads are in progress.")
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

private struct BentoSleepToggleButton: View {
    let isEnabled: Bool
    let isActivelyPreventing: Bool
    let isMini: Bool
    let palette: BentoPalette
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isEnabled ? "cup.and.heat.waves.fill" : "cup.and.saucer")
                    .font(.system(size: isMini ? 13 : 13.5, weight: .medium))
                    .foregroundStyle(isEnabled ? palette.orange : palette.headerText.opacity(isHovering ? 0.85 : 0.55))

                if !isMini {
                    Text(L10n.t("No sleep mode"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isEnabled ? palette.orange : palette.headerText.opacity(isHovering ? 0.85 : 0.55))
                }
            }
            .padding(.horizontal, isMini ? 7 : 9)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(isEnabled ? L10n.t("No sleep mode: enabled") : L10n.t("No sleep mode: disabled"))
    }

    private var backgroundColor: Color {
        if isEnabled {
            let base: Double = isActivelyPreventing ? 0.22 : 0.14
            return palette.orange.opacity(isHovering ? base + 0.06 : base)
        }
        return isHovering ? palette.headerHover : Color.clear
    }

    private var borderColor: Color {
        guard isEnabled else { return Color.clear }
        return palette.orange.opacity(isActivelyPreventing ? 0.55 : 0.30)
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
                .foregroundStyle(isActive ? Color.white : palette.headerText)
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
