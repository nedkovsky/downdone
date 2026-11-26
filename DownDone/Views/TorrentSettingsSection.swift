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

    @State private var listenPortText = ""
    @State private var dhtPortText = ""
    @State private var portError: String?
    @FocusState private var focusedPortField: PortField?

    @State private var cacheSummary: TorrentCleanupSummary = .empty

    @State private var isDefaultTorrentHandler = false
    @State private var currentTorrentHandlerName: String?
    @State private var isUpdatingAssociation = false
    @State private var associationError: String?

    private enum PortField: Hashable {
        case listen
        case dht
    }

    private enum ParsedPort {
        case empty
        case valid(UInt16)
        case invalid
    }

    private static let seedRatioPresets: [Double] = [1.0, 1.5, 2.0, 0.0]
    private static let seedTimePresets: [Int] = [0, 30, 60, 120, 360, 1440]
    private static let cacheRetentionPresets: [Int] = [0, 7, 30, 90]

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

            seedingSection

            Divider()

            networkAndPrivacySection

            Divider()

            metadataCacheSection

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
            loadSettings()
            downloads.setMaxConcurrentTorrentDownloads(settings.maxConcurrentDownloads)
            refreshTorrentAssociation()
            refreshCacheSummary()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshTorrentAssociation()
            refreshCacheSummary()
        }
        .onChange(of: focusedPortField) { oldValue, newValue in
            if oldValue != nil, newValue == nil {
                applyManualPorts()
            }
        }
    }

    // MARK: - Seeding (B-10-1)

    private var seedingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                L10n.t("Seed after download completes"),
                isOn: Binding(
                    get: { settings.seedAfterDownload },
                    set: { value in
                        settings.seedAfterDownload = value
                        settings.save()
                    }
                )
            )
            .toggleStyle(.checkbox)

            if settings.seedAfterDownload {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text(L10n.t("DownDone will keep uploading in the background after a torrent finishes until you stop seeding or a limit is reached."))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.28))
                )

                if isCompact {
                    VStack(alignment: .leading, spacing: 10) {
                        seedRatioPicker
                        seedTimePicker
                    }
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        seedRatioPicker
                        seedTimePicker
                    }
                }
            }
        }
    }

    private var seedRatioPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("Seed ratio limit"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker(
                L10n.t("Seed ratio limit"),
                selection: Binding(
                    get: { settings.seedRatioLimit },
                    set: { value in
                        settings.seedRatioLimit = TorrentSettings.clampSeedRatio(value)
                        settings.save()
                    }
                )
            ) {
                Text("1.0").tag(1.0)
                Text("1.5").tag(1.5)
                Text("2.0").tag(2.0)
                Text(L10n.t("Unlimited")).tag(0.0)
                if !Self.seedRatioPresets.contains(settings.seedRatioLimit) {
                    Text(String(format: "%.2f", locale: L10n.locale, settings.seedRatioLimit))
                        .tag(settings.seedRatioLimit)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: isCompact ? .infinity : 170, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var seedTimePicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("Seed time limit"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker(
                L10n.t("Seed time limit"),
                selection: Binding(
                    get: { settings.seedTimeMinutes },
                    set: { value in
                        settings.seedTimeMinutes = TorrentSettings.clampSeedTimeMinutes(value)
                        settings.save()
                    }
                )
            ) {
                Text(L10n.t("No time limit")).tag(0)
                Text(L10n.t("30 min")).tag(30)
                Text(L10n.t("1 hour")).tag(60)
                Text(L10n.t("2 hours")).tag(120)
                Text(L10n.t("6 hours")).tag(360)
                Text(L10n.t("24 hours")).tag(1440)
                if !Self.seedTimePresets.contains(settings.seedTimeMinutes) {
                    Text(L10n.f("%lld min", settings.seedTimeMinutes))
                        .tag(settings.seedTimeMinutes)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: isCompact ? .infinity : 170, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Network & Privacy (B-10-2 & B-10-4)

    private var networkAndPrivacySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("Network & Privacy"))
                .font(.callout.weight(.medium))

            VStack(alignment: .leading, spacing: 6) {
                Toggle(
                    L10n.t("Enable DHT over IPv6"),
                    isOn: Binding(
                        get: { settings.enableDHT6 },
                        set: { value in
                            settings.enableDHT6 = value
                            settings.save()
                        }
                    )
                )
                .toggleStyle(.checkbox)

                Toggle(
                    L10n.t("Require encrypted peer connections"),
                    isOn: Binding(
                        get: { settings.requirePeerEncryption },
                        set: { value in
                            settings.requirePeerEncryption = value
                            settings.save()
                        }
                    )
                )
                .toggleStyle(.checkbox)

                Toggle(
                    L10n.t("Disable DHT and peer exchange (tracker-only)"),
                    isOn: Binding(
                        get: { settings.disablePeerDiscovery },
                        set: { value in
                            settings.disablePeerDiscovery = value
                            settings.save()
                        }
                    )
                )
                .toggleStyle(.checkbox)
            }

            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    portField(
                        title: L10n.t("Incoming TCP port"),
                        text: $listenPortText,
                        field: .listen
                    )
                    portField(
                        title: L10n.t("DHT UDP port"),
                        text: $dhtPortText,
                        field: .dht
                    )
                    applyPortsButton
                }
            } else {
                HStack(alignment: .bottom, spacing: 14) {
                    portField(
                        title: L10n.t("Incoming TCP port"),
                        text: $listenPortText,
                        field: .listen
                    )
                    portField(
                        title: L10n.t("DHT UDP port"),
                        text: $dhtPortText,
                        field: .dht
                    )
                    applyPortsButton
                }
            }

            if let portError {
                Label(portError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(L10n.t("HTTP/HTTPS trackers and web seeds are routed through a local filtering proxy. UPnP, NAT-PMP, and Local Peer Discovery remain disabled."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func portField(
        title: String,
        text: Binding<String>,
        field: PortField
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(L10n.t("Auto"), text: text)
                .textFieldStyle(.roundedBorder)
                .focused($focusedPortField, equals: field)
                .frame(width: 120)
                .onSubmit { applyManualPorts() }
                .onChange(of: text.wrappedValue) { _, _ in
                    if portError != nil,
                       case .invalid = parsePort(listenPortText) {
                        return
                    }
                    if portError != nil,
                       case .invalid = parsePort(dhtPortText) {
                        return
                    }
                    portError = nil
                }
        }
    }

    private var hasPendingPortChanges: Bool {
        let savedListen = settings.manualListenPort.map(String.init) ?? ""
        let savedDHT = settings.manualDHTPort.map(String.init) ?? ""
        return listenPortText.trimmingCharacters(in: .whitespacesAndNewlines) != savedListen
            || dhtPortText.trimmingCharacters(in: .whitespacesAndNewlines) != savedDHT
    }

    private var applyPortsButton: some View {
        Button(L10n.t("Apply")) {
            applyManualPorts()
        }
        .controlSize(.small)
        .disabled(!hasPendingPortChanges && portError == nil)
    }

    // MARK: - Completed Torrent Metadata Cache (B-10-5)

    private var metadataCacheSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("Completed Torrent Metadata Cache"))
                .font(.callout.weight(.medium))

            let retentionControl = HStack(spacing: 8) {
                Text(L10n.t("Retention"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker(
                    L10n.t("Retention"),
                    selection: Binding(
                        get: { settings.cacheRetentionDays },
                        set: { value in
                            settings.cacheRetentionDays = TorrentSettings.clampCacheRetentionDays(value)
                            settings.save()
                        }
                    )
                ) {
                    Text(L10n.t("Manual only")).tag(0)
                    Text(L10n.t("7 days")).tag(7)
                    Text(L10n.t("30 days")).tag(30)
                    Text(L10n.t("90 days")).tag(90)
                    if !Self.cacheRetentionPresets.contains(settings.cacheRetentionDays) {
                        Text(L10n.f("%lld days", settings.cacheRetentionDays))
                            .tag(settings.cacheRetentionDays)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 160, alignment: .leading)
            }

            let summaryText = Text(cacheSummaryDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)

            let cleanUpButton = Button(L10n.t("Clean Up…")) {
                confirmAndCleanUpMetadataCache()
            }
            .controlSize(.small)
            .disabled(cacheSummary.directoryCount == 0)

            retentionControl

            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    summaryText
                    cleanUpButton
                }
            } else {
                HStack(spacing: 12) {
                    summaryText
                    Spacer(minLength: 12)
                    cleanUpButton
                }
            }
        }
    }

    private var cacheSummaryDescription: String {
        guard cacheSummary.directoryCount > 0 else {
            return L10n.t("No completed torrent metadata cached.")
        }
        let formattedSize = ByteCountFormatter.string(
            fromByteCount: cacheSummary.totalBytes,
            countStyle: .file
        )
        return L10n.f(
            "Cleanable cache: %@ (%@)",
            ItemCountFormatter.string(cacheSummary.directoryCount),
            formattedSize
        )
    }

    private func refreshCacheSummary() {
        cacheSummary = downloads.torrentMetadataCacheSummary()
    }

    private func confirmAndCleanUpMetadataCache() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.t("Clean Up Completed Torrent Metadata?")
        alert.informativeText = L10n.t("Only private copies of metadata for completed torrents will be removed. Unfinished downloads, downloaded files, and original .torrent files are never touched.")
        alert.addButton(withTitle: L10n.t("Cancel"))
        let cleanButton = alert.addButton(withTitle: L10n.t("Clean Up"))
        cleanButton.hasDestructiveAction = true

        guard alert.runModal() == .alertSecondButtonReturn else { return }

        _ = downloads.cleanupCompletedTorrentMetadata()
        refreshCacheSummary()
    }

    private func loadSettings() {
        settings = TorrentSettings.load()
        downloadLimitText = settings.maxDownloadKBps > 0 ? String(settings.maxDownloadKBps) : ""
        uploadLimitText = settings.maxUploadKBps > 0 ? String(settings.maxUploadKBps) : ""
        listenPortText = settings.manualListenPort.map(String.init) ?? ""
        dhtPortText = settings.manualDHTPort.map(String.init) ?? ""
        portError = nil
    }

    private func parsePort(_ text: String) -> ParsedPort {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        guard let raw = Int(trimmed),
              let sanitized = TorrentSettings.sanitizeManualPort(raw) else {
            return .invalid
        }
        return .valid(sanitized)
    }

    private func applyManualPorts() {
        let parsedListen = parsePort(listenPortText)
        let parsedDHT = parsePort(dhtPortText)

        if case .invalid = parsedListen {
            portError = L10n.t("Enter a port between 1024 and 65535, or leave blank for Auto.")
            return
        }
        if case .invalid = parsedDHT {
            portError = L10n.t("Enter a port between 1024 and 65535, or leave blank for Auto.")
            return
        }

        let listenValue: UInt16? = switch parsedListen {
        case .empty: nil
        case .valid(let port): port
        case .invalid: nil
        }
        let dhtValue: UInt16? = switch parsedDHT {
        case .empty: nil
        case .valid(let port): port
        case .invalid: nil
        }

        portError = nil
        settings.manualListenPort = listenValue
        settings.manualDHTPort = dhtValue
        settings.save()
        listenPortText = settings.manualListenPort.map(String.init) ?? ""
        dhtPortText = settings.manualDHTPort.map(String.init) ?? ""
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
