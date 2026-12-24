import AppKit
import SwiftUI

struct ActiveDownloadsView: View {
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        Group {
            if downloads.activeJobs.isEmpty,
               downloads.queuedJobs.isEmpty,
               downloads.pausedJobs.isEmpty,
               downloads.attentionJobs.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("No Active Downloads"), systemImage: "arrow.down.circle")
                } description: {
                    Text(L10n.t("Select files or folders in storage or download them from a public link."))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if !downloads.activeJobs.isEmpty {
                            DownloadSection(title: L10n.t("Now"), systemImage: "arrow.down.circle.fill") {
                                VStack(spacing: 12) {
                                    ForEach(downloads.activeJobs) { job in
                                        ActiveDownloadCard(job: job)
                                    }
                                }
                            }
                        }

                        if !downloads.pausedJobs.isEmpty {
                            DownloadSection(title: L10n.t("Paused"), systemImage: "pause.circle") {
                                VStack(spacing: 12) {
                                    ForEach(downloads.pausedJobs) { job in
                                        PausedDownloadCard(job: job)
                                    }
                                }
                            }
                        }

                        if !downloads.queuedJobs.isEmpty {
                            DownloadSection(title: L10n.t("Queued"), systemImage: "clock") {
                                VStack(spacing: 0) {
                                    ForEach(Array(downloads.queuedJobs.enumerated()), id: \.element.id) { index, job in
                                        if index > 0 {
                                            Divider()
                                                .padding(.leading, 46)
                                        }
                                        QueuedDownloadRow(job: job)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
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

                        if !downloads.attentionJobs.isEmpty {
                            DownloadSection(
                                title: L10n.t("Needs Attention"),
                                systemImage: "exclamationmark.triangle"
                            ) {
                                Button(L10n.t("Clear")) {
                                    downloads.clearAttentionJobs()
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                                .foregroundStyle(.secondary)
                                .help(L10n.t("Clear errors and cancelled downloads"))
                            } content: {
                                VStack(spacing: 12) {
                                    ForEach(downloads.attentionJobs) { job in
                                        AttentionDownloadCard(job: job)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 900, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(L10n.t("Active"))
    }
}

struct CompletedDownloadsView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager

    var isCompact: Bool = false

    @State private var filter: HistoryFilter = .all
    @State private var showingClearConfirmation = false

    var body: some View {
        Group {
            if downloads.historyJobs.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("Download History is Empty"), systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(L10n.t("Completed, failed, cancelled, and interrupted downloads will appear here."))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        completedHeader

                        if let historySaveError = downloads.historySaveError {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(L10n.f("Failed to save history: %@", historySaveError))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if filteredJobs.isEmpty {
                            ContentUnavailableView {
                                Label(L10n.t("No downloads with this status"), systemImage: "line.3.horizontal.decrease.circle")
                            } description: {
                                Text(L10n.t("Change the filter to see other items."))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                        } else {
                            ForEach(filteredJobs) { job in
                                HistoryDownloadCard(job: job, isCompact: isCompact)
                            }
                        }

                        Text(L10n.t("History is preserved across app restarts. Clearing history does not delete downloaded files."))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: 900, alignment: .leading)
                    .padding(isCompact ? 16 : 24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(L10n.t("Completed"))
        .alert(L10n.t("Clear download history?"), isPresented: $showingClearConfirmation) {
            Button(L10n.t("Cancel"), role: .cancel) {}
            Button(L10n.t("Clear"), role: .destructive) {
                downloads.clearHistory()
            }
        } message: {
            Text(L10n.t("Only history entries will be removed. Downloaded files will remain on disk."))
        }
    }

    @ViewBuilder
    private var completedHeader: some View {
        let titleRow = HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L10n.t("Download History"))
                .font(.title3.weight(.semibold))
            Text(ItemCountFormatter.string(downloads.historyJobs.count))
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        let controlsRow = HStack(spacing: 8) {
            Picker(L10n.t("Status"), selection: $filter) {
                ForEach(HistoryFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 170)

            Button(role: .destructive) {
                showingClearConfirmation = true
            } label: {
                Label(isCompact ? L10n.t("Clear") : L10n.t("Clear History"), systemImage: "trash")
            }
            .controlSize(.small)
            .fixedSize()
            .help(L10n.t("Clear download history"))
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 10) {
                titleRow
                controlsRow
            }
        } else {
            HStack(spacing: 12) {
                titleRow
                Spacer()
                controlsRow
            }
        }
    }

    private var filteredJobs: [DownloadJob] {
        downloads.historyJobs.filter { filter.matches($0.status) }
    }
}

private enum HistoryFilter: String, CaseIterable, Identifiable {
    case all
    case completed
    case failed
    case cancelled
    case interrupted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: L10n.t("All Statuses")
        case .completed: L10n.t("Completed")
        case .failed: L10n.t("filter.failed", default: "Failed")
        case .cancelled: L10n.t("filter.cancelled", default: "Cancelled")
        case .interrupted: L10n.t("filter.interrupted", default: "Interrupted")
        }
    }

    func matches(_ status: DownloadStatus) -> Bool {
        switch self {
        case .all: true
        case .completed: status == .completed
        case .failed: status == .failed
        case .cancelled: status == .cancelled
        case .interrupted: status == .interrupted
        }
    }
}

// MARK: - Active job

private struct ActiveDownloadCard: View {
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob

    @State private var isPausing = false
    @State private var isCancelling = false
    @State private var isStoppingSeeding = false

    private var isSeeding: Bool {
        downloads.canStopSeeding(job)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(nsImage: FileIconProvider.icon(for: job))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(job.displayDestination)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(job.displayDestination)
                }

                Spacer(minLength: 12)

                if job.engineID == .lanShare {
                    P2PRouteBadge(route: .lan)
                } else if job.engineID == .p2pShare, let route = job.p2pRoute {
                    P2PRouteBadge(route: route)
                }

                if let privacy = job.torrentPrivacy {
                    TorrentPrivacyIcons(privacy: privacy)
                }

                StatusBadge(
                    color: isSeeding
                        ? .green
                        : (job.activeStageTitle == nil
                            ? (job.status == .preparing ? .orange : .blue)
                            : .blue),
                    text: job.activeStageTitle ?? job.activityTitle
                )

                if isSeeding {
                    Button {
                        isStoppingSeeding = true
                        downloads.stopSeeding(jobID: job.id)
                    } label: {
                        Label(L10n.t("Stop Seeding"), systemImage: "stop.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                    .disabled(isStoppingSeeding)
                } else {
                    if downloads.canPause(job) {
                        Button {
                            isPausing = true
                            Task {
                                await downloads.pause(jobID: job.id)
                                isPausing = false
                            }
                        } label: {
                            Label(L10n.t("Pause"), systemImage: "pause.circle")
                        }
                        .controlSize(.small)
                        .disabled(isPausing || isCancelling)
                    }

                    Button {
                        isCancelling = true
                        Task {
                            await downloads.cancel(jobID: job.id)
                            isCancelling = false
                        }
                    } label: {
                        Label(L10n.t("Cancel"), systemImage: "stop.circle")
                    }
                    .controlSize(.small)
                    .disabled(isCancelling)
                }
            }

            if let progress = job.progress {
                HStack(spacing: 10) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(isSeeding ? .green : nil)
                    Text(DownloadFormatter.percent(progress) ?? "")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if job.engineID == .torrent {
                TorrentMetricsRow(job: job)
            }
            if job.engineID == .archiveExtract {
                ArchiveExtractionProgressDetails(job: job, showFilesList: true)
            }

            HStack(spacing: 8) {
                Text(DownloadFormatter.progressDetails(for: job))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)

                Spacer(minLength: 8)

                let kindLabel = job.isDirectory
                    ? L10n.t("Folder")
                    : (job.engineID == .ytdlp ? L10n.t("Media") : L10n.t("File"))
                Text("\(job.accountDisplayName) · \(kindLabel)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .cardStyle()
        .onChange(of: job.id) {
            isPausing = false
            isCancelling = false
            isStoppingSeeding = false
        }
        .onChange(of: job.status) {
            isPausing = false
            isStoppingSeeding = false
        }
        .onChange(of: job.stage) {
            if job.stage != .seeding {
                isStoppingSeeding = false
            }
        }
    }
}

private struct PausedDownloadCard: View {
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob
    @State private var showingReplaceLink = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(nsImage: FileIconProvider.icon(for: job))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(job.displayDestination)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 12)

                StatusBadge(color: .orange, text: L10n.t("Paused"))

                Button(L10n.t("Resume")) {
                    downloads.resume(jobID: job.id)
                }
                .controlSize(.small)

                if downloads.canReplaceLink(job) {
                    Button(L10n.t("Replace Link")) {
                        showingReplaceLink = true
                    }
                    .controlSize(.small)
                }

                Button {
                    Task { await downloads.cancel(jobID: job.id) }
                } label: {
                    Label(L10n.t("Cancel"), systemImage: "stop.circle")
                }
                .controlSize(.small)
            }
            .sheet(isPresented: $showingReplaceLink) {
                ReplaceLinkSheet(job: job)
            }

            if let progress = job.progress {
                HStack(spacing: 10) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                    Text(DownloadFormatter.percent(progress) ?? "")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
            }

            Text(DownloadFormatter.progressDetails(for: job))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)

            if job.engineID == .archiveExtract {
                ArchiveExtractionProgressDetails(job: job, showFilesList: true)
            }
        }
        .cardStyle()
    }
}

private struct ArchiveExtractionProgressDetails: View {
    let job: DownloadJob
    let showFilesList: Bool
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let totalFiles = job.archiveTotalFiles, totalFiles > 0 {
                let extracted = job.archiveExtractedFiles ?? 0
                let written = ByteCountFormatter.string(
                    fromByteCount: job.archiveUncompressedWritten ?? 0,
                    countStyle: .file
                )
                let uncompTotal = ByteCountFormatter.string(
                    fromByteCount: job.archiveUncompressedTotal ?? 0,
                    countStyle: .file
                )
                HStack(spacing: 8) {
                    Text(L10n.f("Extracted %lld of %lld files", Int64(extracted), Int64(totalFiles)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(written) / \(uncompTotal)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if let current = job.archiveCurrentEntry, !current.isEmpty, job.status.isActive {
                        Text("· \(current)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            if showFilesList, let paths = job.archiveEntryPaths, !paths.isEmpty {
                DisclosureGroup(
                    L10n.f("Selected files (%lld)", Int64(job.archiveTotalFiles ?? paths.count)),
                    isExpanded: $isExpanded
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(paths.prefix(50).enumerated()), id: \.offset) { _, entryPath in
                            Text(entryPath)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        let total = job.archiveTotalFiles ?? paths.count
                        if total > 50 {
                            Text(L10n.f("...and %lld more", Int64(total - 50)))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct TorrentPrivacyIcons: View {
    let privacy: TorrentPrivacyModes

    var body: some View {
        HStack(spacing: 5) {
            icon(
                privacy.requireEncryption ? "lock.fill" : "lock.open",
                title: L10n.t("Require encrypted peer connections"),
                enabled: privacy.requireEncryption
            )
            icon(
                privacy.anonymousMode ? "eye.slash.fill" : "eye",
                title: L10n.t("Anonymous mode (hide client identity)"),
                enabled: privacy.anonymousMode
            )
        }
        .font(.caption)
        .fixedSize()
    }

    private func icon(_ systemName: String, title: String, enabled: Bool) -> some View {
        let status = enabled ? L10n.t("On") : L10n.t("Off")
        return Image(systemName: systemName)
            .foregroundStyle(enabled ? .primary : .tertiary)
            .hoverTooltip("\(title) · \(status)", alignment: .topLeading)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(status))
    }
}

private struct TorrentMetricsRow: View {
    let job: DownloadJob

    var body: some View {
        HStack(spacing: 12) {
            if let upload = DownloadFormatter.speed(job.uploadSpeed) {
                Label(L10n.f("upload %@", upload), systemImage: "arrow.up")
            }
            if let uploaded = job.uploadedBytes {
                let formatted = ByteCountFormatter.string(
                    fromByteCount: uploaded,
                    countStyle: .file
                )
                Label(L10n.f("Uploaded %@", formatted), systemImage: "arrow.up.circle")
            }
            if let ratio = job.seedRatio {
                Label(L10n.f("Ratio %.2f", ratio), systemImage: "arrow.up.arrow.down")
            }
            if let peers = job.peerCount {
                Label(L10n.f("peers %lld", peers), systemImage: "person.2")
            }
            if let seeders = job.seederCount {
                Label(L10n.f("seeds %lld", seeders), systemImage: "bolt.horizontal")
            }
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .foregroundStyle(job.stage == .seeding ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
        .monospacedDigit()
        .lineLimit(1)
    }
}

private struct QueuedDownloadRow: View {
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob

    @State private var isCancelling = false

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: FileIconProvider.icon(for: job))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(job.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Button {
                isCancelling = true
                Task {
                    await downloads.cancel(jobID: job.id)
                    isCancelling = false
                }
            } label: {
                Label(L10n.t("Cancel"), systemImage: "stop.circle")
            }
            .controlSize(.small)
            .disabled(isCancelling)
        }
        .padding(.vertical, 7)
    }

    private var subtitle: String {
        var parts = [job.status == .waitingForDrive ? job.driveWaitTitle : (job.isUpload ? L10n.t("Waiting to upload") : L10n.t("Waiting to start"))]
        if let size = DownloadFormatter.bytes(job.expectedSize) {
            parts.append(size)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Attention / completed

private struct AttentionDownloadCard: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob
    @State private var showingReplaceLink = false

    private var backoff: CloudPreflightBackoffState? {
        guard job.status == .failed, job.engineID == .rclone else { return nil }
        return accountManager.preflightBackoff(forAccountID: job.accountID)
    }

    var body: some View {
        Group {
            if let backoff {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    cardContent(
                        activeBackoff: backoff.isActive(at: context.date) ? backoff : nil,
                        now: context.date
                    )
                }
            } else {
                cardContent(activeBackoff: nil, now: Date())
            }
        }
        .cardStyle()
    }

    private func cardContent(
        activeBackoff: CloudPreflightBackoffState?,
        now: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Image(nsImage: FileIconProvider.icon(for: job))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(
                        job.status == .failed
                            ? (job.isUpload ? L10n.t("Upload failed") : L10n.t("Download failed"))
                            : (job.isUpload ? L10n.t("Upload cancelled") : L10n.t("Download cancelled"))
                    )
                        .font(.caption)
                        .foregroundStyle(job.status == .failed ? Color.red : Color.secondary)
                }

                Spacer(minLength: 12)

                if !job.isUpload, job.engineID != .lanShare, job.destinationExists {
                    Button(L10n.t("Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([job.destinationURL])
                    }
                    .controlSize(.small)
                }

                if job.uploadNeedsReconnect {
                    Button(L10n.t("Reconnect")) {
                        appModel.navigate(to: .settings)
                    }
                    .controlSize(.small)
                }

                if downloads.canReplaceLink(job) {
                    Button(L10n.t("Replace Link")) {
                        showingReplaceLink = true
                    }
                    .controlSize(.small)
                }

                if downloads.canRetry(job) {
                    if let activeBackoff {
                        let remaining = activeBackoff.remainingSeconds(at: now)
                        let formatted = CloudCredentialUnavailableError.formattedRetryInterval(
                            TimeInterval(remaining)
                        )
                        Button(L10n.f("Retry in %@", formatted)) {
                            downloads.retry(jobID: job.id)
                        }
                        .controlSize(.small)
                        .monospacedDigit()
                        .disabled(true)
                    } else {
                        Button(L10n.t("Retry")) {
                            downloads.retry(jobID: job.id)
                        }
                        .controlSize(.small)
                    }
                }

                Button {
                    downloads.removeJob(jobID: job.id)
                } label: {
                    Label(L10n.t("Remove"), systemImage: "trash")
                }
                .controlSize(.small)
                .help(L10n.t("Remove from list"))
            }

            if let errorMessage = job.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(job.status == .failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if job.p2pNeedsConnectivityHelp && (job.status == .failed || job.status == .interrupted) {
                P2PConnectivitySuggestionBanner(
                    mode: .p2p,
                    onOpenSettings: { appModel.openP2PConnectivitySettings() }
                )
            }

            if let activeBackoff {
                PreflightBackoffNotice(state: activeBackoff, compact: true, referenceDate: now)
            }

            Text(job.displayDestination)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .sheet(isPresented: $showingReplaceLink) {
            ReplaceLinkSheet(job: job)
        }
    }
}

private struct HistoryDownloadCard: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    let job: DownloadJob
    var isCompact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: FileIconProvider.icon(for: job))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: isCompact ? 28 : 32, height: isCompact ? 28 : 32)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(job.name)
                            .font(.body.weight(.medium))
                            .lineLimit(isCompact ? 2 : 1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if job.engineID == .lanShare {
                            P2PRouteBadge(route: .lan)
                        }

                        Circle()
                            .fill(color(for: job.status))
                            .frame(width: 8, height: 8)
                            .help(job.displayStatusTitle)
                            .accessibilityLabel(job.displayStatusTitle)
                    }

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isCompact ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(displayPath)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(job.displayDestination)
                }
            }

            if let errorMessage = job.errorMessage,
               job.status == .failed || job.status == .interrupted {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(job.status == .failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if job.p2pNeedsConnectivityHelp && (job.status == .failed || job.status == .interrupted) {
                P2PConnectivitySuggestionBanner(
                    mode: .p2p,
                    onOpenSettings: { appModel.openP2PConnectivitySettings() }
                )
            }

            if job.engineID == .archiveExtract {
                ArchiveExtractionProgressDetails(job: job, showFilesList: true)
            }

            HStack(spacing: 8) {
                if !job.isUpload, (job.engineID != .lanShare || job.status == .completed) {
                    Button {
                        openInFinder(job.destinationURL, isDirectory: job.isDirectory)
                    } label: {
                        Label(L10n.t("In Finder"), systemImage: "folder")
                    }
                    .controlSize(.small)
                    .disabled(!job.destinationExists)
                    .help(job.destinationExists ? L10n.t("Show in Finder") : L10n.t("File no longer exists at this path"))
                }

                if job.uploadNeedsReconnect {
                    Button(L10n.t("Reconnect")) {
                        appModel.navigate(to: .settings)
                    }
                    .controlSize(.small)
                }

                sourceButton

                if downloads.canRedownload(job) {
                    Button {
                        if downloads.redownload(jobID: job.id) != nil {
                            appModel.selection = .activeDownloads
                            appModel.goHome()
                        }
                    } label: {
                        Label(L10n.t("Retry"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(L10n.t("Download again"))
                } else if downloads.canRetry(job) {
                    Button {
                        if downloads.retry(jobID: job.id) != nil {
                            appModel.selection = .activeDownloads
                            appModel.goHome()
                        }
                    } label: {
                        Label(L10n.t("Retry"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(job.isUpload ? L10n.t("Retry upload") : L10n.t("Retry download"))
                }

                Spacer(minLength: 0)

                Button {
                    downloads.removeJob(jobID: job.id)
                } label: {
                    if isCompact {
                        Image(systemName: "trash")
                    } else {
                        Label(L10n.t("Remove"), systemImage: "trash")
                    }
                }
                .controlSize(.small)
                .help(L10n.t("Remove from history"))
                .accessibilityLabel(L10n.t("Remove from history"))
            }
        }
        .padding(isCompact ? 13 : 16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
        .contextMenu {
            Button(role: .destructive) {
                downloads.removeJob(jobID: job.id)
            } label: {
                Label(L10n.t("Remove from history"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var sourceButton: some View {
        if let source = job.historySource {
            switch source {
            case .storageFolder(let path):
                if let connection = appModel.sourceStorage(for: job) {
                    Button {
                        appModel.openSourceFolder(path, in: connection)
                    } label: {
                        Label(L10n.t("Open Source"), systemImage: "folder")
                    }
                    .controlSize(.small)
                }
            case .website(let url):
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label(L10n.t("Open Source"), systemImage: "arrow.up.right.square")
                }
                .controlSize(.small)
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = job.engineID == .lanShare ? [] : [job.accountDisplayName]

        if let size = DownloadFormatter.bytes(job.displayTotalBytes) {
            parts.append(size)
        }
        if let torrent = job.torrent, torrent.selectedFileCount != torrent.metadata.fileCount {
            parts.append(
                L10n.f(
                    "%@ of %@",
                    ItemCountFormatter.string(torrent.selectedFileCount),
                    ItemCountFormatter.string(torrent.metadata.fileCount)
                )
            )
        }
        parts.append(job.historyDate.listDisplayString)
        return parts.joined(separator: " · ")
    }

    private var displayPath: String {
        if job.isUpload { return job.displayDestination }
        let path = job.destinationURL.path
        let home = NSHomeDirectory()
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func openInFinder(_ url: URL, isDirectory: Bool) {
        if isDirectory {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func color(for status: DownloadStatus) -> Color {
        switch status {
        case .completed: .green
        case .failed: .red
        case .cancelled: .secondary
        case .paused, .waitingForDrive: .orange
        case .interrupted: .orange
        case .queued, .preparing, .downloading: .blue
        }
    }
}

// MARK: - Bottom bar

struct DownloadBottomBar: View {
    @ObservedObject var downloads: DownloadManager
    let onOpenActive: () -> Void

    var body: some View {
        if let job = downloads.currentJob {
            VStack(spacing: 0) {
                Divider()

                HStack(spacing: 12) {
                    Image(nsImage: FileIconProvider.icon(for: job))
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(job.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if job.status == .completed && job.isUpload {
                                Text(L10n.t("Uploaded"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if job.status == .queued || job.status == .waitingForDrive {
                                Text(job.status == .waitingForDrive ? job.status.title : job.displayStatusTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if job.status == .paused {
                                Text(job.displayStatusTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if job.stage == .seeding {
                                Text(L10n.t("Seeding"))
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else if let percent = DownloadFormatter.percent(job.progress) {
                                Text(percent)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if job.status == .queued || job.status == .waitingForDrive {
                            Text(job.status == .waitingForDrive ? job.driveWaitTitle : (job.isUpload ? L10n.t("Waiting to upload") : L10n.t("Waiting to start")))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if job.status == .paused {
                            ProgressView(value: job.progress ?? 0)
                                .progressViewStyle(.linear)
                        } else if let progress = job.progress {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .tint(job.stage == .seeding ? .green : nil)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                        }
                    }

                    if let speed = DownloadFormatter.speed(job.stage == .seeding ? job.uploadSpeed : job.speed) {
                        Text(speed)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 74, alignment: .trailing)
                    }

                    Button(L10n.t("Active"), action: onOpenActive)
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
            .background(.regularMaterial)
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Section

private struct DownloadSection<Accessory: View, Content: View>: View {
    let title: String
    let systemImage: String
    let accessory: Accessory
    let content: Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory()
        self.content = content()
    }

    init(
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) where Accessory == EmptyView {
        self.title = title
        self.systemImage = systemImage
        self.accessory = EmptyView()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.headline)
                Spacer()
                accessory
            }
            content
        }
    }
}
