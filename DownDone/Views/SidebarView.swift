import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var shareManager: P2PShareSessionManager
    @EnvironmentObject private var torrentShareManager: TorrentShareSessionManager

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $appModel.selection) {
                Section(SidebarLayout.downloadsSectionTitle) {
                    sidebarRow(.activeDownloads)
                    sidebarRow(.completedDownloads)
                    sidebarRow(.share)
                }

                Section(SidebarLayout.linkSectionTitle) {
                    SidebarActionRow(
                        title: SidebarLayout.insertTitle,
                        systemImage: SidebarLayout.insertSystemImage,
                        help: SidebarLayout.insertHelp,
                        accessibilityLabel: SidebarLayout.insertAccessibilityLabel
                    ) {
                        appModel.openLinkSheet()
                    }

                    SidebarActionRow(
                        title: SidebarLayout.torrentTitle,
                        systemImage: SidebarLayout.torrentSystemImage,
                        help: SidebarLayout.torrentHelp,
                        accessibilityLabel: SidebarLayout.torrentAccessibilityLabel
                    ) {
                        appModel.chooseTorrentFile()
                    }
                }

                Section(SidebarLayout.storageSectionTitle) {
                    ForEach(appModel.storageConnections) { connection in
                        storageRow(connection)
                            .tag(SidebarDestination.storage(connection.id))
                    }

                    Label(L10n.t("Add Storage"), systemImage: "plus.circle")
                        .tag(SidebarDestination.addStorage)
                        .help(L10n.t("Connect a new storage"))
                }

                Section {
                    sidebarRow(.settings)
                }
            }
            .listStyle(.sidebar)

            Divider()
            statusFooter
        }
    }

    private func sidebarRow(_ destination: SidebarDestination) -> some View {
        HStack(spacing: 6) {
            Label(destination.title, systemImage: destination.systemImage)

            Spacer(minLength: 4)

            if let count = count(for: destination), count > 0 {
                Text("\(count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .tag(destination)
        .help(destination.title)
    }

    private func storageRow(_ connection: StorageConnection) -> some View {
        HStack(spacing: 7) {
            ProviderIcon(
                providerID: connection.providerID,
                size: 16,
                fallbackSystemImage: appModel.registry.provider(for: connection.providerID)?.systemImage ?? "externaldrive"
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(connection.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(appModel.registry.provider(for: connection.providerID)?.displayName ?? connection.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .help("\(connection.displayName) · \(connection.providerID.rawValue)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.f("Storage %@", connection.displayName))
    }

    private func count(for destination: SidebarDestination) -> Int? {
        switch destination {
        case .activeDownloads:
            downloads.activeOrQueuedCount
        case .completedDownloads:
            downloads.historyJobs.count
        case .share:
            shareManager.activeSessionsCount + torrentShareManager.activeSessionsCount
        case .storage, .addStorage, .settings:
            nil
        }
    }

    private var statusFooter: some View {
        Button {
            appModel.selection = .settings
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(appModel.isRcloneAvailable ? Color.green : Color.red)
                    .frame(width: 6, height: 6)

                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 0)

                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .help(L10n.t("Open Settings"))
    }

    private var statusText: String {
        if appModel.isDiscoveringRclone && !appModel.isRcloneAvailable {
            return L10n.t("Searching for rclone…")
        }
        if let version = appModel.rcloneVersion {
            return version
        }
        return L10n.t("rclone not found")
    }
}

/// Строка-действие в секции «Ссылка». Одинаковое оформление для «Вставить»
/// и «Torrent…»: нейтральный фон, hover, без акцентной заливки и без `.tag`.
private struct SidebarActionRow: View {
    let title: String
    let systemImage: String
    let help: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Label(title, systemImage: systemImage)
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
        }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}
