import SwiftUI

// MARK: - File row

struct FileRowView: View {
    let item: StorageItem
    let onOpen: () -> Void
    let onDownload: () -> Void
    var onPreview: (() -> Void)? = nil
    var onOpenArchive: (() -> Void)? = nil
    var handlesDoubleTap: Bool = true

    private var isZipArchive: Bool {
        !item.isDirectory && item.name.lowercased().hasSuffix(".zip")
    }

    var body: some View {
        if item.isDirectory || isZipArchive {
            rowBody
                .accessibilityAction(named: Text(isZipArchive ? L10n.t("Open archive") : L10n.t("Open"))) {
                    if isZipArchive, let onOpenArchive {
                        onOpenArchive()
                    } else {
                        onOpen()
                    }
                }
        } else {
            rowBody
        }
    }

    private var rowBody: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: FileIconProvider.icon(for: item))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 20, height: 20)
                if isZipArchive {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(1.5)
                        .background(Circle().fill(Color.accentColor))
                        .offset(x: 3, y: 2)
                }
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)
                    if isZipArchive {
                        Text("ZIP")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                    }
                }

                if let modified = item.modified {
                    Text(modified.listDisplayString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 24)

            if !item.isDirectory {
                Text(FileSizeFormatter.string(for: item.size ?? 0))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 72, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard handlesDoubleTap else { return }
            if isZipArchive, let onOpenArchive {
                onOpenArchive()
            } else {
                onOpen()
            }
        }
        .contextMenu {
            if isZipArchive, let onOpenArchive {
                Button {
                    onOpenArchive()
                } label: {
                    Label(L10n.t("Open archive"), systemImage: "doc.zipper")
                }
                Button {
                    onDownload()
                } label: {
                    Label(L10n.t("Download entire archive"), systemImage: "arrow.down.circle")
                }
            } else {
                if let onPreview, !item.isDirectory, PreviewFormat.isSupported(fileName: item.name, mimeType: item.mimeType) {
                    Button {
                        onPreview()
                    } label: {
                        Label(L10n.t("Preview"), systemImage: "eye")
                    }
                    Divider()
                }

                Button {
                    onDownload()
                } label: {
                    Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                }

                if item.isDirectory {
                    Divider()
                    Button(L10n.t("Open"), action: onOpen)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(item.isDirectory ? L10n.t("Double-click to open folder") : (isZipArchive ? L10n.t("Double-click to open archive") : ""))
    }

    private var accessibilityLabel: String {
        if item.isDirectory {
            return L10n.f("Folder %@", item.name)
        }
        return L10n.f("File %@, %@", item.name, FileSizeFormatter.string(for: item.size ?? 0))
    }
}

// MARK: - Browser header

struct BrowserHeader: View {
    let breadcrumbs: [StorageBrowserViewModel.Breadcrumb]
    let canGoBack: Bool
    let isLoading: Bool
    let itemCount: Int
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onSelectBreadcrumb: (StorageBrowserViewModel.Breadcrumb) -> Void

    var body: some View {
        HStack(spacing: 10) {
            if canGoBack {
                Button(action: onBack) {
                    Image(systemName: "arrow.turn.left.up")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.t("Up one level"))
                .accessibilityLabel(L10n.t("Up one level"))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, breadcrumb in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }

                        if index == breadcrumbs.count - 1 {
                            Text(breadcrumb.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                        } else {
                            Button {
                                onSelectBreadcrumb(breadcrumb)
                            } label: {
                                Text(breadcrumb.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(L10n.f("Go to folder \"%@\"", breadcrumb.title))
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: 520, alignment: .leading)

            Spacer(minLength: 8)

            if isLoading && itemCount > 0 {
                ProgressView()
                    .controlSize(.small)
                    .help(L10n.t("Loading contents"))
            }

            if itemCount > 0 && !isLoading {
                Text(ItemCountFormatter.string(itemCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(isLoading)
            .help(L10n.t("Refresh"))
            .accessibilityLabel(L10n.t("Refresh"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - Empty and error states

struct FolderEmptyView: View {
    var body: some View {
        ContentUnavailableView {
            Label(L10n.t("Folder is empty"), systemImage: "folder")
        } description: {
            Text(L10n.t("There are no files or subfolders in this storage folder."))
        }
    }
}

struct PreflightBackoffNotice: View {
    let state: CloudPreflightBackoffState
    var compact: Bool = false
    var referenceDate: Date? = nil

    var body: some View {
        if let referenceDate {
            noticeBody(at: referenceDate)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                noticeBody(at: context.date)
            }
        }
    }

    @ViewBuilder
    private func noticeBody(at now: Date) -> some View {
        if state.isActive(at: now) {
            let remaining = state.remainingSeconds(at: now)
            let formatted = CloudCredentialUnavailableError.formattedRetryInterval(
                TimeInterval(remaining)
            )
            HStack(spacing: compact ? 6 : 8) {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                Text(
                    L10n.f(
                        "Authorization retry paused for %@ (attempt %lld)",
                        formatted,
                        state.consecutiveFailures
                    )
                )
                .font(compact ? .caption : .callout)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, compact ? 5 : 7)
            .background(
                RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
                    .fill(Color.orange.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.28))
            )
        }
    }
}

struct LoadErrorView: View {
    let message: String
    var backoffState: CloudPreflightBackoffState? = nil
    let onRetry: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        if let backoffState {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(
                    activeBackoff: backoffState.isActive(at: context.date) ? backoffState : nil,
                    now: context.date
                )
            }
        } else {
            content(activeBackoff: nil, now: Date())
        }
    }

    @ViewBuilder
    private func content(activeBackoff: CloudPreflightBackoffState?, now: Date) -> some View {
        ContentUnavailableView {
            Label(L10n.t("Failed to load contents"), systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 10) {
                Text(message)
                    .textSelection(.enabled)

                if let activeBackoff {
                    PreflightBackoffNotice(state: activeBackoff, referenceDate: now)
                }
            }
        } actions: {
            if let activeBackoff {
                let remaining = activeBackoff.remainingSeconds(at: now)
                let formatted = CloudCredentialUnavailableError.formattedRetryInterval(
                    TimeInterval(remaining)
                )
                Button(L10n.f("Retry in %@", formatted), action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .monospacedDigit()
                    .disabled(true)
            } else {
                Button(L10n.t("Retry"), action: onRetry)
                    .buttonStyle(.borderedProminent)
            }

            Button(L10n.t("Check connection"), action: onOpenSettings)
        }
    }
}

struct NoRemoteView: View {
    let message: String?
    let isRefreshing: Bool
    let onRetry: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(L10n.t("No storages connected"), systemImage: "cloud.slash")
        } description: {
            Text(message ?? L10n.t("Choose a provider. The connection will appear in the Storages section."))
                .textSelection(.enabled)
        } actions: {
            Button(L10n.t("Search again"), action: onRetry)
                .buttonStyle(.borderedProminent)
                .disabled(isRefreshing)

            Button(L10n.t("Open connections"), action: onOpenSettings)
        }
    }
}

// MARK: - rclone missing

struct MissingRcloneView: View {
    let isSearching: Bool
    let errorMessage: String?
    let onChoose: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "terminal")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text(L10n.t("rclone not found"))
                    .font(.title2.weight(.semibold))
                Text(L10n.t("Bundled rclone is required to connect storages. Check Components in Settings and try again."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("Checked paths"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(RcloneLocator.knownPathsForDisplay)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .frame(maxWidth: 460)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 460)
            }

            HStack(spacing: 10) {
                Button(action: onChoose) {
                    Label(L10n.t("Choose rclone…"), systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)

                Button(L10n.t("Search again"), action: onRetry)
                    .disabled(isSearching)
            }

            if isSearching {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Shared styling

struct StatusBadge: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
    }
}

extension View {
    func cardStyle() -> some View {
        modifier(CardModifier())
    }

    func hoverTooltip(_ text: String, alignment: Alignment = .top) -> some View {
        modifier(HoverTooltipModifier(text: text, alignment: alignment))
    }
}

private struct HoverTooltipModifier: ViewModifier {
    let text: String
    let alignment: Alignment

    @State private var showTooltip = false
    @State private var hoverTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                hoverTask?.cancel()
                hoverTask = nil
                if hovering, !text.isEmpty {
                    hoverTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            showTooltip = true
                        }
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.08)) {
                        showTooltip = false
                    }
                }
            }
            .onDisappear {
                hoverTask?.cancel()
                hoverTask = nil
                showTooltip = false
            }
            .overlay(alignment: alignment) {
                if showTooltip, !text.isEmpty {
                    HoverTooltipBubble(text: text)
                        .offset(y: tooltipOffsetY)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .allowsHitTesting(false)
                }
            }
            .zIndex(showTooltip ? 200 : 0)
    }

    private var tooltipOffsetY: CGFloat {
        switch alignment {
        case .bottom, .bottomLeading, .bottomTrailing:
            return 32
        default:
            return -32
        }
    }
}

private struct HoverTooltipBubble: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.primary)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(colorScheme == .dark ? Color(white: 0.22) : Color(nsColor: .windowBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: 6, y: 2)
    }
}

struct P2PRouteBadge: View {
    let route: P2PTransportRoute

    private var tint: Color {
        route == .lan ? .green : .blue
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: route.systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(route.title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(tint.opacity(0.12))
        )
    }
}
