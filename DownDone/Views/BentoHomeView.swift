import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Главный экран в стиле Bento v5:
/// - Полный режим: 3 колонки, нижняя часть («Активные» + «Завершённые») тянется вниз при изменении высоты окна.
/// - Мини-режим (~380 pt): компактная вертикальная сетка с быстрыми действиями, активными загрузками и свёрнутыми секциями.
struct BentoHomeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var shareManager: P2PShareSessionManager
    @EnvironmentObject private var torrentShareManager: TorrentShareSessionManager
    @EnvironmentObject private var lanShareManager: LANShareManager

    let isMini: Bool

    @State private var showAllActive = false
    @State private var isTorrentDropTargeted = false
    @State private var isShareDropTargeted = false
    @State private var isPausingAll = false

    private static let initialActiveLimit = 10

    private var palette: BentoPalette {
        BentoPalette(colorScheme: colorScheme)
    }

    private var ongoingJobs: [DownloadJob] {
        downloads.ongoingJobs
    }

    private var activeShareCount: Int {
        shareManager.activeSessionsCount + torrentShareManager.activeSessionsCount
    }

    private var activeSharedFilesCount: Int {
        let p2pFiles = shareManager.sessions
            .filter { $0.state.isActive }
            .reduce(0) { $0 + $1.fileCount }
        let torrentFiles = torrentShareManager.sessions
            .filter { $0.state.isActive }
            .reduce(0) { $0 + $1.fileCount }
        return p2pFiles + torrentFiles
    }

    var body: some View {
        if isMini {
            miniLayout
        } else {
            normalLayout
        }
    }

    // MARK: - Normal layout (900+ pt)

    private var normalLayout: some View {
        GeometryReader { geo in
            let gap: CGFloat = BentoPalette.gridGap
            let totalWidth = max(0, geo.size.width - gap)
            let rightColWidth = min(max(totalWidth * 0.345, 250), 360)
            let leftAreaWidth = max(0, totalWidth - rightColWidth)
            let topRowHeight: CGFloat = 128
            let shareHeight: CGFloat = 158
            let storagesHeight: CGFloat = 164

            HStack(alignment: .top, spacing: gap) {
                // Левые две колонки: [Скачать | Torrent] сверху, [Активные] снизу на всю оставшуюся высоту.
                VStack(spacing: gap) {
                    HStack(spacing: gap) {
                        downloadActionCard(mini: false)
                        torrentActionCard(mini: false)
                    }
                    .frame(height: topRowHeight)

                    activeDownloadsCard(mini: false)
                        .frame(maxHeight: .infinity)
                }
                .frame(width: leftAreaWidth, height: geo.size.height)

                // Правая колонка: [Хранилища], [Поделиться], [Завершённые] (растягивается вниз).
                VStack(spacing: gap) {
                    storagesCard(mini: false)
                        .frame(height: storagesHeight)

                    shareCard(mini: false)
                        .frame(height: shareHeight)

                    completedCard(mini: false)
                        .frame(maxHeight: .infinity)
                }
                .frame(width: rightColWidth, height: geo.size.height)
            }
        }
        .padding(.horizontal, BentoPalette.gridGap)
        .padding(.bottom, BentoPalette.gridGap)
    }

    // MARK: - Mini layout (~380 pt)

    private var miniLayout: some View {
        VStack(spacing: BentoPalette.gridGap) {
            HStack(spacing: BentoPalette.gridGap) {
                downloadActionCard(mini: true)
                torrentActionCard(mini: true)
            }
            .frame(height: 46)

            activeDownloadsCard(mini: true)
                .frame(minHeight: 110, maxHeight: .infinity)

            miniCompletedBar
                .frame(height: 44)

            miniStoragesBar
                .frame(height: 44)

            miniShareBar
                .frame(height: 44)
        }
        .padding(.horizontal, BentoPalette.gridGap)
        .padding(.bottom, BentoPalette.gridGap)
    }

    // MARK: - Card 1: Скачать (любые ссылки)

    private func downloadActionCard(mini: Bool) -> some View {
        BentoActionTile(
            title: L10n.t("Download"),
            subtitle: mini ? nil : L10n.t("Any links"),
            systemImage: "link",
            palette: palette,
            mini: mini,
            isDropTargeted: false
        ) {
            appModel.openLinkSheet()
        }
    }

    // MARK: - Card 2: Torrent (клик + drop-зона на весь блок)

    private func torrentActionCard(mini: Bool) -> some View {
        BentoActionTile(
            title: "P2P",
            subtitle: mini ? nil : ".torrent",
            systemImage: "arrow.down.doc",
            palette: palette,
            mini: mini,
            isDropTargeted: isTorrentDropTargeted
        ) {
            appModel.chooseTorrentFile()
        }
        .onDrop(of: [.fileURL], isTargeted: $isTorrentDropTargeted) { providers in
            handleTorrentDrop(providers)
        }
    }

    // MARK: - Card 3: Хранилища (последние посещённые + кнопка полного списка)

    private func storagesCard(mini: Bool) -> some View {
        let recent = appModel.recentStorages(limit: appModel.storageConnections.count)
        let totalCount = appModel.storageConnections.count

        return VStack(alignment: .leading, spacing: 10) {
            BentoCardHeaderLink(
                title: L10n.t("Storages"),
                count: totalCount,
                help: L10n.t("All Storages"),
                palette: palette
            ) {
                appModel.navigate(to: .storages)
            }

            if recent.isEmpty {
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    BentoPillButton(
                        title: L10n.t("Connect Storage"),
                        systemImage: "plus",
                        palette: palette
                    ) {
                        appModel.navigate(to: .addStorage)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                BentoTwoRowStorageLayout(spacing: 6) {
                    ForEach(recent) { connection in
                        BentoPillButton(
                            title: connection.displayName,
                            dotColor: palette.green,
                            providerID: connection.providerID,
                            palette: palette
                        ) {
                            appModel.openStorage(connection)
                        }
                    }
                    BentoPillButton(title: L10n.t("More"), systemImage: "ellipsis", palette: palette) {
                        appModel.navigate(to: .storages)
                    }
                }
                .clipped()
                Spacer(minLength: 0)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: BentoPalette.cardRadius, style: .continuous)
                .fill(palette.card)
        )
    }

    private var miniStoragesBar: some View {
        let storages = appModel.recentStorages(limit: 8)
        return HStack(spacing: 8) {
            if storages.isEmpty {
                BentoPillButton(
                    title: L10n.t("Connect Storage"),
                    systemImage: "plus",
                    palette: palette,
                    compact: true
                ) {
                    appModel.navigate(to: .addStorage)
                }
                Spacer(minLength: 4)
            } else {
                BentoSingleRowFittingLayout(spacing: 6) {
                    ForEach(storages) { connection in
                        BentoPillButton(
                            title: connection.displayName,
                            dotColor: palette.green,
                            providerID: connection.providerID,
                            palette: palette,
                            compact: true
                        ) {
                            appModel.openStorage(connection)
                        }
                    }
                }
                .clipped()
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            BentoDrillDownButton(
                help: L10n.t("All Storages"),
                palette: palette,
                size: 24,
                iconSize: 11
            ) {
                appModel.navigate(to: .storages)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: BentoPalette.miniCardRadius, style: .continuous)
                .fill(palette.card)
        )
    }

    // MARK: - Card 4: Активные загрузки

    private func activeDownloadsCard(mini: Bool) -> some View {
        let allOngoing = ongoingJobs
        let displayed: [DownloadJob] = {
            if showAllActive || allOngoing.count <= Self.initialActiveLimit {
                return allOngoing
            }
            return Array(allOngoing.prefix(Self.initialActiveLimit))
        }()
        let hiddenCount = max(0, allOngoing.count - displayed.count)

        return VStack(alignment: .leading, spacing: 0) {
            // Заголовок
            HStack(spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L10n.t("Active"))
                        .font(.system(size: mini ? 14 : 19, weight: .semibold))
                        .tracking(mini ? -0.2 : -0.4)
                        .foregroundStyle(palette.ink)
                    if !allOngoing.isEmpty {
                        Text("\(allOngoing.count)")
                            .font(.system(size: mini ? 11 : 13, weight: .medium))
                            .foregroundStyle(palette.muted)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 6)

                if downloads.totalDownloadSpeed > 0,
                   let speedText = DownloadFormatter.speed(downloads.totalDownloadSpeed) {
                    HStack(spacing: 6) {
                        BentoStatusDot(color: palette.green)
                        Text(speedText)
                            .font(.system(size: mini ? 11 : 12, weight: .medium))
                            .foregroundStyle(palette.muted)
                            .monospacedDigit()
                    }
                } else if !downloads.activeJobs.isEmpty {
                    HStack(spacing: 6) {
                        BentoStatusDot(color: palette.green)
                        Text(L10n.t("Downloading…"))
                            .font(.system(size: mini ? 11 : 12))
                            .foregroundStyle(palette.muted)
                    }
                } else if !downloads.pausedJobs.isEmpty {
                    HStack(spacing: 6) {
                        BentoStatusDot(color: palette.orange)
                        Text(L10n.t("Paused"))
                            .font(.system(size: mini ? 11 : 12))
                            .foregroundStyle(palette.muted)
                    }
                }
            }
            .padding(.bottom, mini ? 8 : 10)

            // Содержимое
            if allOngoing.isEmpty {
                activeEmptyState(mini: mini)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 0) {
                        ForEach(displayed) { job in
                            BentoActiveDownloadRow(
                                job: job,
                                palette: palette,
                                mini: mini
                            )
                        }

                        if hiddenCount > 0 {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    showAllActive = true
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(L10n.f("%lld more", hiddenCount))
                                        .font(.system(size: mini ? 11 : 12, weight: .medium))
                                        .foregroundStyle(palette.ink)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.muted)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule()
                                        .fill(palette.soft)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                        } else if showAllActive && allOngoing.count > Self.initialActiveLimit {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    showAllActive = false
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(L10n.t("Collapse"))
                                        .font(.system(size: mini ? 11 : 12, weight: .medium))
                                        .foregroundStyle(palette.muted)
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.muted)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(palette.soft)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Футер (только когда есть загрузки)
            if !allOngoing.isEmpty && (!mini || downloads.hasPausableActiveJobs || !downloads.pausedJobs.isEmpty) {
                HStack(spacing: 8) {
                    Text(L10n.plural("%lld downloads", count: allOngoing.count, defaultOne: "%lld download", defaultOther: "%lld downloads"))
                        .font(.system(size: mini ? 11 : 12))
                        .foregroundStyle(palette.muted)

                    Spacer(minLength: 8)

                    if downloads.hasPausableActiveJobs {
                        Button {
                            guard !isPausingAll else { return }
                            isPausingAll = true
                            Task {
                                await downloads.pauseAll()
                                isPausingAll = false
                            }
                        } label: {
                            Text(isPausingAll ? L10n.t("Pausing…") : L10n.t("Pause All"))
                                .font(.system(size: mini ? 11 : 12, weight: .medium))
                                .foregroundStyle(palette.muted)
                        }
                        .buttonStyle(.plain)
                        .disabled(isPausingAll)
                    } else if !downloads.pausedJobs.isEmpty {
                        Button {
                            downloads.resumeAll()
                        } label: {
                            Text(L10n.t("Resume All"))
                                .font(.system(size: mini ? 11 : 12, weight: .medium))
                                .foregroundStyle(palette.muted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, mini ? 8 : 10)
            }
        }
        .padding(mini ? 12 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(
                cornerRadius: mini ? BentoPalette.miniCardRadius : BentoPalette.cardRadius,
                style: .continuous
            )
                .fill(palette.card)
        )
    }

    private func activeEmptyState(mini: Bool) -> some View {
        Text("Empty")
            .font(.system(size: mini ? 22 : 26, weight: .semibold))
            .tracking(-0.6)
            .foregroundStyle(palette.ink.opacity(0.14))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Card 5: Поделиться (вся карточка — drop-зона)

    private func shareCard(mini: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            BentoCardHeaderLink(
                title: L10n.t("Share"),
                help: L10n.t("All Shares"),
                palette: palette
            ) {
                appModel.navigate(to: .share)
            }

            Button {
                appModel.chooseFilesToShare()
            } label: {
                Text(L10n.t("Drag files or folders here"))
                    .font(.callout)
                    .foregroundStyle(isShareDropTargeted ? palette.ink : palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isShareDropTargeted ? palette.softHover : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            nearbyShareDevices(limit: 2)
            HStack(spacing: 8) {
                if activeSharedFilesCount > 0 {
                    HStack(spacing: 6) {
                        BentoStatusDot(color: palette.red)
                        Text(L10n.plural("%lld files", count: activeSharedFilesCount, defaultOne: "%lld file", defaultOther: "%lld files"))
                            .font(.caption)
                            .foregroundStyle(palette.muted)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
                connectPhoneButton
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: BentoPalette.cardRadius, style: .continuous)
                .fill(isShareDropTargeted ? palette.soft : palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BentoPalette.cardRadius, style: .continuous)
                .strokeBorder(
                    isShareDropTargeted ? palette.muted : Color.clear,
                    style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isShareDropTargeted) { providers in
            handleShareDrop(providers)
        }
    }

    private var miniShareBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                appModel.navigate(to: .share)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(L10n.t("Share")).font(.callout.weight(.semibold))
                        if activeSharedFilesCount > 0 { BentoStatusDot(color: palette.red) }
                    }
                    nearbyShareDevices(limit: 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            connectPhoneButton
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .background(isShareDropTargeted ? palette.soft : palette.card,
                    in: RoundedRectangle(cornerRadius: BentoPalette.miniCardRadius))
        .onDrop(of: [.fileURL], isTargeted: $isShareDropTargeted) { providers in
            handleShareDrop(providers)
        }
    }

    private var connectPhoneButton: some View {
        Button {
            appModel.openPhoneSharing()
        } label: {
            Label(L10n.t("Connect") + " (QR)", systemImage: "qrcode")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help(L10n.t("Connect phone (QR)"))
        .accessibilityLabel(L10n.t("Connect phone (QR)"))
    }

    private func nearbyShareDevices(limit: Int) -> some View {
        let peers = lanShareManager.peers
        let names = peers.prefix(limit).map(\.name).joined(separator: " · ")
        let remaining = peers.count - min(limit, peers.count)
        let summary = peers.isEmpty ? lanShareManager.discoveryError ?? L10n.t("No nearby devices found.") : names
        return HStack(spacing: 5) {
            Image(systemName: "network").accessibilityHidden(true)
            Text(summary).lineLimit(1)
            if remaining > 0 { Text("+\(remaining)").fixedSize() }
        }
        .font(.caption)
        .foregroundStyle(palette.muted)
        .help(peers.isEmpty ? summary : peers.map(\.name).joined(separator: "\n"))
    }

    // MARK: - Card 6: Завершённые

    private func completedCard(mini: Bool) -> some View {
        let recent = Array(downloads.historyJobs.prefix(20))

        return VStack(alignment: .leading, spacing: 8) {
            BentoCardHeaderLink(
                title: L10n.t("Completed"),
                count: downloads.historyJobs.count,
                help: L10n.t("Download History"),
                palette: palette
            ) {
                appModel.navigate(to: .completedDownloads)
            }

            if recent.isEmpty {
                Spacer(minLength: 0)
                Text(L10n.t("No completed downloads yet"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(recent) { job in
                            BentoRecentRow(job: job, palette: palette)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: BentoPalette.cardRadius, style: .continuous)
                .fill(palette.card)
        )
    }

    private var miniCompletedBar: some View {
        let totalCount = downloads.historyJobs.count
        return BentoMiniLinkTile(
            title: L10n.t("Completed"),
            badgeText: totalCount > 0 ? "\(totalCount)" : nil,
            badgeDotColor: nil,
            isDropTargeted: false,
            palette: palette
        ) {
            appModel.navigate(to: .completedDownloads)
        }
    }

    // MARK: - Drop handlers

    private func handleTorrentDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            accepted = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL, url.pathExtension.lowercased() == "torrent" else {
                    return
                }
                Task { @MainActor in
                    appModel.openTorrentFile(url)
                }
            }
        }
        return accepted
    }

    private func handleShareDrop(_ providers: [NSItemProvider]) -> Bool {
        let validProviders = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !validProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let collector = DroppedURLCollector()

        for provider in validProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL {
                    collector.append(url)
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            let urls = collector.urls
            guard !urls.isEmpty else { return }
            Task { @MainActor in
                appModel.openShare(with: urls)
            }
        }
        return true
    }
}

// MARK: - Bento Action Tile (Скачать / Torrent)

private struct BentoActionTile: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let palette: BentoPalette
    let mini: Bool
    let isDropTargeted: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if mini {
                    HStack(spacing: 8) {
                        BentoIconChip(
                            systemImage: systemImage,
                            palette: palette,
                            size: 24,
                            iconSize: 12
                        )
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        BentoIconChip(
                            systemImage: systemImage,
                            palette: palette,
                            size: 34,
                            iconSize: 15
                        )
                        Spacer(minLength: 8)
                        Text(title)
                            .font(.system(size: 19, weight: .semibold))
                            .tracking(-0.4)
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.muted)
                                .lineLimit(1)
                                .padding(.top, 2)
                        }
                    }
                    .padding(18)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(
                    cornerRadius: mini ? BentoPalette.miniCardRadius : BentoPalette.cardRadius,
                    style: .continuous
                )
                    .fill((isHovering || isDropTargeted) ? palette.soft : palette.card)
            )
            .overlay(
                RoundedRectangle(
                    cornerRadius: mini ? BentoPalette.miniCardRadius : BentoPalette.cardRadius,
                    style: .continuous
                )
                    .strokeBorder(
                        isDropTargeted ? palette.muted : Color.clear,
                        style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                    )
            )
            .contentShape(
                RoundedRectangle(
                    cornerRadius: mini ? BentoPalette.miniCardRadius : BentoPalette.cardRadius,
                    style: .continuous
                )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Mini Full-Card Navigation Button (Завершённые / Поделиться)

private struct BentoMiniLinkTile: View {
    let title: String
    let badgeText: String?
    let badgeDotColor: Color?
    let isDropTargeted: Bool
    let palette: BentoPalette
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)

                if let badgeDotColor {
                    BentoStatusDot(color: badgeDotColor)
                }

                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.muted)
                        .monospacedDigit()
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isHovering ? palette.ink : palette.muted)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: BentoPalette.miniCardRadius, style: .continuous)
                    .fill((isHovering || isDropTargeted) ? palette.soft : palette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BentoPalette.miniCardRadius, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? palette.muted : Color.clear,
                        style: StrokeStyle(lineWidth: 2, dash: [5, 4])
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: BentoPalette.miniCardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Active Download Row

private struct BentoActiveDownloadRow: View {
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob
    let palette: BentoPalette
    let mini: Bool

    @State private var isPausing = false
    @State private var isCancelling = false
    @State private var isStoppingSeeding = false

    private var isSeeding: Bool {
        downloads.canStopSeeding(job)
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(palette.line)
                .frame(height: 1)

            HStack(alignment: .center, spacing: mini ? 8 : 11) {
                if !mini {
                    BentoIconChip(
                        systemImage: iconName,
                        palette: palette,
                        size: 34,
                        iconSize: 15
                    )
                }

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Text(job.name)
                            .font(.system(size: mini ? 12 : 13, weight: .semibold))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(job.name)
                        if let privacy = job.torrentPrivacy {
                            TorrentPrivacyIcons(privacy: privacy)
                        }
                    }

                    HStack(spacing: 8) {
                        Text(sizeText)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(statusOrSpeedText)
                            .foregroundStyle(isSeeding ? palette.green : palette.muted)
                            .lineLimit(1)
                    }
                    .font(.system(size: mini ? 10 : 11.5))
                    .foregroundStyle(palette.muted)
                    .monospacedDigit()
                    .padding(.top, 3)

                    BentoProgressBar(
                        progress: job.progress,
                        palette: palette,
                        isPaused: job.status == .paused,
                        isSeeding: isSeeding
                    )
                    .padding(.top, mini ? 6 : 8)
                }

                if !isSeeding, let percent = DownloadFormatter.percent(job.progress) {
                    Text(percent)
                        .font(.system(size: mini ? 11 : 12, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .monospacedDigit()
                        .frame(minWidth: mini ? 30 : 34, alignment: .trailing)
                }

                HStack(spacing: 5) {
                    if isSeeding {
                        BentoRoundButton(
                            systemImage: "stop.fill",
                            help: L10n.t("Stop Seeding"),
                            palette: palette,
                            size: mini ? 26 : 30,
                            iconSize: mini ? 10 : 11,
                            disabled: isStoppingSeeding
                        ) {
                            isStoppingSeeding = true
                            downloads.stopSeeding(jobID: job.id)
                        }
                    } else {
                        if job.status == .paused {
                            BentoRoundButton(
                                systemImage: "play.fill",
                                help: L10n.t("Resume"),
                                palette: palette,
                                size: mini ? 26 : 30,
                                iconSize: mini ? 10 : 11
                            ) {
                                downloads.resume(jobID: job.id)
                            }
                        } else if downloads.canPause(job) {
                            BentoRoundButton(
                                systemImage: "pause.fill",
                                help: L10n.t("Pause"),
                                palette: palette,
                                size: mini ? 26 : 30,
                                iconSize: mini ? 10 : 11,
                                disabled: isPausing || isCancelling
                            ) {
                                isPausing = true
                                Task {
                                    await downloads.pause(jobID: job.id)
                                    isPausing = false
                                }
                            }
                        }

                        BentoRoundButton(
                            systemImage: "xmark",
                            help: L10n.t("Cancel"),
                            palette: palette,
                            size: mini ? 26 : 30,
                            iconSize: mini ? 10 : 11,
                            disabled: isCancelling
                        ) {
                            isCancelling = true
                            Task {
                                await downloads.cancel(jobID: job.id)
                                isCancelling = false
                            }
                        }
                    }
                }
            }
            .padding(.vertical, mini ? 10 : 12)
        }
        .onChange(of: job.status) { _, _ in
            isPausing = false
            isCancelling = false
            isStoppingSeeding = false
        }
        .onChange(of: job.stage) { _, newStage in
            if newStage != .seeding {
                isStoppingSeeding = false
            }
        }
    }

    private var iconName: String {
        if isSeeding {
            return "arrow.up.doc"
        }
        return switch job.engineID {
        case .torrent: "arrow.down.doc"
        case .ytdlp: "play.rectangle"
        case .p2pShare, .lanShare: "arrow.left.arrow.right"
        case .rclone, .cloudPublic: job.isDirectory ? "folder" : "cloud"
        default: "arrow.down"
        }
    }

    private var sizeText: String {
        if isSeeding, let uploaded = job.uploadedBytes {
            let formatted = ByteCountFormatter.string(
                fromByteCount: uploaded,
                countStyle: .file
            )
            return L10n.f("Uploaded %@", formatted)
        }
        if let downloaded = DownloadFormatter.bytes(job.bytesDownloaded) {
            if let total = DownloadFormatter.bytes(job.displayTotalBytes) {
                return L10n.f("%@ of %@", downloaded, total)
            }
            return downloaded
        }
        if let total = DownloadFormatter.bytes(job.displayTotalBytes) {
            return total
        }
        return job.accountDisplayName
    }

    private var statusOrSpeedText: String {
        if job.stage == .seeding {
            var parts: [String] = [L10n.t("Seeding")]
            if let uploadSpeed = DownloadFormatter.speed(job.uploadSpeed) {
                parts.append(uploadSpeed)
            }
            if let ratio = job.seedRatio {
                parts.append(L10n.f("Ratio %.2f", ratio))
            }
            return parts.joined(separator: " · ")
        }
        switch job.status {
        case .paused:
            return L10n.t("Paused")
        case .queued:
            return L10n.t("Queued")
        case .preparing:
            return job.activeStageTitle ?? L10n.t("Preparing…")
        case .downloading:
            var parts: [String] = []
            if let stage = job.activeStageTitle, job.stage != .downloading {
                parts.append(stage)
            }
            if let speed = DownloadFormatter.speed(job.speed) {
                parts.append(speed)
            }
            if let eta = DownloadFormatter.eta(job.eta), let progress = job.progress, progress < 1 {
                parts.append(eta)
            }
            return parts.isEmpty ? L10n.t("Downloading…") : parts.joined(separator: " · ")
        default:
            return job.status.title
        }
    }
}

private struct BentoProgressBar: View {
    let progress: Double?
    let palette: BentoPalette
    let isPaused: Bool
    var isSeeding: Bool = false

    private var fillColor: Color {
        if isSeeding { return palette.green }
        if isPaused { return palette.muted }
        return palette.ink
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.line)

                if let progress {
                    let clamped = min(1, max(0, progress))
                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(clamped > 0 ? 4 : 0, geo.size.width * clamped))
                } else {
                    Capsule()
                        .fill(palette.muted.opacity(0.6))
                        .frame(width: geo.size.width * 0.28)
                }
            }
        }
        .frame(height: 4)
    }
}

// MARK: - Recent Completed Row

private struct BentoRecentRow: View {
    let job: DownloadJob
    let palette: BentoPalette

    @State private var isHovering = false

    var body: some View {
        Button {
            if job.status == .completed,
               FileManager.default.fileExists(atPath: job.destinationURL.path) {
                NSWorkspace.shared.activateFileViewerSelecting([job.destinationURL])
            }
        } label: {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(palette.line)
                    .frame(height: 1)

                HStack(spacing: 10) {
                    Image(systemName: statusIcon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(statusColor)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(metaLine)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.muted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.vertical, 10)
                .background(isHovering ? palette.soft.opacity(0.55) : Color.clear)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(job.status == .completed ? L10n.t("Show in Finder") : job.status.title)
    }

    private var statusIcon: String {
        switch job.status {
        case .completed: "checkmark"
        case .failed: "exclamationmark.triangle"
        case .cancelled, .interrupted: "xmark"
        default: "clock"
        }
    }

    private var statusColor: Color {
        switch job.status {
        case .completed: palette.ink
        case .failed: palette.red
        case .cancelled, .interrupted: palette.orange
        default: palette.muted
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if let size = DownloadFormatter.bytes(job.displayTotalBytes ?? (job.bytesDownloaded > 0 ? job.bytesDownloaded : nil)) {
            parts.append(size)
        }
        if job.status != .completed {
            parts.append(job.status.title)
        } else {
            parts.append(relativeDate(job.historyDate))
        }
        return parts.joined(separator: " · ")
    }

    private func relativeDate(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return L10n.t("Today")
        }
        if Calendar.current.isDateInYesterday(date) {
            return L10n.t("Yesterday")
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - Thread-safe URL collector for drop

private final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
