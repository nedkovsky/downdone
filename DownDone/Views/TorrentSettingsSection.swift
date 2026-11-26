import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Компактная секция BitTorrent в настройках. Не меняет HTTP-лимиты.
struct TorrentSettingsSection: View {
    @EnvironmentObject private var downloads: DownloadManager

    var isCompact: Bool = false

    @State private var settings = TorrentSettings.load()
    @State private var downloadLimitText = ""
    @State private var uploadLimitText = ""
    @State private var limitError: String?

    @State private var isDefaultTorrentHandler = false
    @State private var currentTorrentHandlerName: String?
    @State private var isUpdatingAssociation = false
    @State private var associationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("BitTorrent", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)

            Text(L10n.t("Speed limits. Enter 0 for unlimited; seeding stops automatically after the download finishes."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 14) {
                limitField(
                    title: L10n.t("Download speed"),
                    text: $downloadLimitText,
                    placeholder: "0"
                )
                limitField(
                    title: L10n.t("Upload speed"),
                    text: $uploadLimitText,
                    placeholder: "0"
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Concurrent torrents"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Stepper(
                        value: Binding(
                            get: { settings.maxConcurrentDownloads },
                            set: { value in
                                settings.maxConcurrentDownloads = TorrentSettings.clampConcurrency(value)
                                applyConcurrency()
                            }
                        ),
                        in: 1...TorrentSettings.maximumConcurrentDownloads
                    ) {
                        Text("\(settings.maxConcurrentDownloads)")
                            .monospacedDigit()
                            .frame(width: 18, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let limitError {
                Label(limitError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text(L10n.t("Changes apply to new downloads. Setting 0 removes the speed limit rather than disabling seeding."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            torrentAssociationRow

            if let associationError {
                Label(associationError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardStyle()
        .onAppear {
            settings = TorrentSettings.load()
            downloadLimitText = settings.maxDownloadKBps > 0 ? String(settings.maxDownloadKBps) : ""
            uploadLimitText = settings.maxUploadKBps > 0 ? String(settings.maxUploadKBps) : ""
            downloads.setMaxConcurrentTorrentDownloads(settings.maxConcurrentDownloads)
            refreshTorrentAssociation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshTorrentAssociation()
        }
    }

    @ViewBuilder
    private var torrentAssociationRow: some View {
        let infoBlock = VStack(alignment: .leading, spacing: 2) {
            Text(L10n.t("Open .torrent files with DownDone"))
                .font(.callout.weight(.medium))
            if isDefaultTorrentHandler {
                Text(L10n.t("DownDone is the default app for .torrent files."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let currentName = currentTorrentHandlerName {
                Text(L10n.f("Currently opened with %@.", currentName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.t("Double-clicking a .torrent file in Finder will open it directly in DownDone."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        let controlBlock = Group {
            if isDefaultTorrentHandler {
                Label(L10n.t("Default"), systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                Button {
                    Task { await associateTorrentFiles() }
                } label: {
                    if isUpdatingAssociation {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(L10n.t("Set as Default"))
                    }
                }
                .controlSize(.small)
                .disabled(isUpdatingAssociation)
            }
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                infoBlock
                controlBlock
            }
        } else {
            HStack(spacing: 12) {
                infoBlock
                Spacer(minLength: 12)
                controlBlock
            }
        }
    }

    private static var torrentContentTypes: [UTType] {
        var types: [UTType] = []
        if let byExtension = UTType(filenameExtension: "torrent") {
            types.append(byExtension)
        }
        if let declared = UTType("org.bittorrent.torrent"),
           !types.contains(declared) {
            types.append(declared)
        }
        return types
    }

    private func refreshTorrentAssociation() {
        let currentAppBundleURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let primaryType = Self.torrentContentTypes.first ?? UTType("org.bittorrent.torrent")
        guard let primaryType,
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: primaryType) else {
            isDefaultTorrentHandler = false
            currentTorrentHandlerName = nil
            return
        }

        let resolvedHandler = handlerURL.standardizedFileURL.resolvingSymlinksInPath()
        if resolvedHandler == currentAppBundleURL {
            isDefaultTorrentHandler = true
            currentTorrentHandlerName = nil
        } else {
            isDefaultTorrentHandler = false
            currentTorrentHandlerName = FileManager.default.displayName(atPath: handlerURL.path)
                .replacingOccurrences(of: ".app", with: "")
        }
    }

    private func associateTorrentFiles() async {
        let types = Self.torrentContentTypes
        guard !types.isEmpty else { return }

        isUpdatingAssociation = true
        associationError = nil
        defer { isUpdatingAssociation = false }

        do {
            for type in types {
                try await NSWorkspace.shared.setDefaultApplication(
                    at: Bundle.main.bundleURL,
                    toOpen: type
                )
            }
            refreshTorrentAssociation()
        } catch {
            associationError = L10n.f(
                "Could not set DownDone as the default app for .torrent files: %@",
                error.localizedDescription
            )
            refreshTorrentAssociation()
        }
    }

    private func limitField(
        title: String,
        text: Binding<String>,
        placeholder: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    .onSubmit { applyLimits() }
                    .onChange(of: text.wrappedValue) { _, _ in
                        applyLimits(commitText: false)
                    }
                Text(L10n.t("KB/s"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyLimits(commitText: Bool = true) {
        guard let download = parseLimit(downloadLimitText),
              let upload = parseLimit(uploadLimitText) else {
            limitError = L10n.t("Enter a whole number in KB/s (0 for unlimited) or leave the field blank.")
            return
        }
        limitError = nil
        settings.maxDownloadKBps = download
        settings.maxUploadKBps = upload
        settings.save()
        if commitText {
            downloadLimitText = settings.maxDownloadKBps > 0 ? String(settings.maxDownloadKBps) : ""
            uploadLimitText = settings.maxUploadKBps > 0 ? String(settings.maxUploadKBps) : ""
        }
    }

    private func parseLimit(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        guard let value = Int(trimmed), value >= 0 else { return nil }
        return TorrentSettings.clampKBps(value)
    }

    private func applyConcurrency() {
        settings.maxConcurrentDownloads = TorrentSettings.clampConcurrency(
            settings.maxConcurrentDownloads
        )
        settings.save()
        downloads.setMaxConcurrentTorrentDownloads(settings.maxConcurrentDownloads)
    }
}
