import SwiftUI

/// Полный список подключённых облачных хранилищ (открывается с Bento-карточки «Хранилища»).
struct AllStoragesView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel

    var isCompact: Bool = false

    private var palette: BentoPalette {
        BentoPalette(colorScheme: colorScheme)
    }

    private var orderedConnections: [StorageConnection] {
        let available = appModel.storageConnections
        let recents = appModel.recentStorageIDs
        let rank = Dictionary(uniqueKeysWithValues: recents.enumerated().map { ($1, $0) })
        return available.sorted { lhs, rhs in
            let lRank = rank[lhs.id] ?? Int.max
            let rRank = rank[rhs.id] ?? Int.max
            if lRank != rRank { return lRank < rRank }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection

                Button {
                    appModel.navigate(to: .localFiles)
                } label: {
                    Label(L10n.t("Local files"), systemImage: "internaldrive")
                }
                .buttonStyle(.bordered)

                if orderedConnections.isEmpty {
                    VStack(spacing: 12) {
                        BentoIconChip(systemImage: "externaldrive", palette: palette, size: 46, iconSize: 18)
                        Text(L10n.t("No storages connected"))
                            .font(.headline)
                        Text(L10n.t("Choose a provider. The connection will appear in the Storages section."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                        Button {
                            appModel.navigate(to: .addStorage)
                        } label: {
                            Label(L10n.t("Connect Storage"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(orderedConnections.enumerated()), id: \.element.id) { index, connection in
                            if index > 0 {
                                Divider().padding(.leading, 56)
                            }
                            StorageListRow(
                                connection: connection,
                                providerName: appModel.registry.provider(for: connection.providerID)?.displayName ?? connection.subtitle,
                                systemImage: appModel.registry.provider(for: connection.providerID)?.systemImage ?? "externaldrive",
                                isRecent: appModel.recentStorageIDs.prefix(4).contains(connection.id),
                                palette: palette
                            ) {
                                appModel.openStorage(connection)
                            }
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.soft.opacity(0.6))
                    )
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .padding(isCompact ? 16 : 24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var headerSection: some View {
        let titleBlock = VStack(alignment: .leading, spacing: 3) {
            Text(L10n.t("Connected Storages"))
                .font(.title3.weight(.semibold))
            Text(L10n.t("Select a storage to browse files or add a new connection."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actionsBlock = HStack(spacing: 8) {
            Button {
                Task { await appModel.refreshRemotes() }
            } label: {
                Label(L10n.t("Refresh"), systemImage: "arrow.clockwise")
            }
            .controlSize(.regular)
            .disabled(!appModel.isRcloneAvailable || appModel.isRefreshingRemotes)

            Button {
                appModel.navigate(to: .addStorage)
            } label: {
                Label(L10n.t("Add Storage"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 12) {
                titleBlock
                actionsBlock
            }
        } else {
            HStack(spacing: 10) {
                titleBlock
                Spacer(minLength: 12)
                actionsBlock
            }
        }
    }
}

private struct StorageListRow: View {
    let connection: StorageConnection
    let providerName: String
    let systemImage: String
    let isRecent: Bool
    let palette: BentoPalette
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                ProviderIcon(providerID: connection.providerID, size: 20, fallbackSystemImage: systemImage)
                    .frame(width: 34, height: 34)
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(connection.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)

                        if isRecent {
                            Text(L10n.t("Recent"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.muted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.card))
                        }
                    }

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                BentoStatusDot(color: palette.green)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(isHovering ? palette.softHover.opacity(0.6) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var subtitle: String {
        providerName
    }
}
