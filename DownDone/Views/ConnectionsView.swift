import AppKit
import SwiftUI

struct ConnectionsView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var shareManager: P2PShareSessionManager
    @EnvironmentObject private var torrentShareManager: TorrentShareSessionManager
    @EnvironmentObject private var lanShareManager: LANShareManager
    @EnvironmentObject private var updater: AppUpdater
    @EnvironmentObject private var localization: LocalizationManager

    var isCompact: Bool = false

    @StateObject private var viewModel = ConnectionsViewModel()
    @State private var renamingAccount: Account?
    @State private var reconnectingAccount: Account?
    @State private var renameDraft = ""
    @State private var deviceNameDraft = ""
    @State private var showingActiveTransfersUpdateConfirm = false
    @State private var previewCacheStats: PreviewCacheStats?
    @State private var isClearingPreviewCache = false
    @State private var archiveCacheStats: ArchiveIndexCacheStats?
    @State private var isClearingArchiveCache = false

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    updatesCard
                    appearanceCard
                    languageCard
                    localNetworkCard
                    P2PConnectivitySettingsSection(isCompact: isCompact)
                        .id("p2pConnectivity")
                    TorrentSettingsSection(isCompact: isCompact)
                    ComponentsSection()
                    previewCacheCard
                    archiveCacheCard
                    accountsCard
                    privacyCard
                    if let migrationWarning = accountManager.keychainMigrationWarning {
                        migrationWarningCard(migrationWarning)
                    }
                    projectFooter
                }
                .frame(maxWidth: 860, alignment: .leading)
                .padding(isCompact ? 16 : 24)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                if appModel.pendingSettingsFocusSection == "p2pConnectivity" {
                    DispatchQueue.main.async {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            scrollProxy.scrollTo("p2pConnectivity", anchor: .top)
                        }
                        appModel.pendingSettingsFocusSection = nil
                    }
                }
            }
            .onChange(of: appModel.pendingSettingsFocusSection) { _, section in
                guard section == "p2pConnectivity" else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    scrollProxy.scrollTo("p2pConnectivity", anchor: .top)
                }
                appModel.pendingSettingsFocusSection = nil
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(L10n.t("Settings"))
        .sheet(item: $renamingAccount) { account in
            renameSheet(account)
        }
        .sheet(item: $reconnectingAccount) { account in
            reconnectSheet(account)
        }
        .confirmationDialog(
            L10n.t("Update and restart DownDone?"),
            isPresented: $showingActiveTransfersUpdateConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.t("Update and Restart"), role: .destructive) {
                updater.installAvailableUpdate()
            }
            Button(L10n.t("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t("There are active downloads or shares. Restarting the app will stop them."))
        }
        .task {
            previewCacheStats = await PreviewCache.shared.stats()
            archiveCacheStats = await ArchiveIndexCache.shared.stats()
            await viewModel.checkAll(accounts: checkableAccounts(accountManager.accounts), using: accountManager)
        }
        .onChange(of: accountManager.accounts) { _, accounts in
            Task {
                await viewModel.checkAll(accounts: checkableAccounts(accounts), using: accountManager)
            }
        }
    }

    private var projectFooter: some View {
        VStack(spacing: 10) {
            Divider()
                .padding(.bottom, 6)
            HStack(spacing: 18) {
                Link(L10n.t("Website"), destination: ProjectLinks.website)
                Link("GitHub", destination: ProjectLinks.repository)
            }
            Link(L10n.f("Made by %@", "denbych"), destination: ProjectLinks.author)
                .font(.caption2)
        }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var privacyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Link(L10n.t("Privacy Policy"), destination: LegalLinks.privacy)
                .font(.headline)
            Text(L10n.t("Independent application. No affiliation with the storage providers."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Link(L10n.t("Third-party notices"), destination: LegalLinks.trademarks)
            Text(L10n.t("Removing a connection does not revoke access at the provider. Manage permissions on the provider's website."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L10n.t("Manage cloud permissions"))
                .font(.caption.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { providerPermissionLinks }
                VStack(alignment: .leading, spacing: 8) { providerPermissionLinks }
            }
        }
        .font(.callout)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private var providerPermissionLinks: some View {
        Group {
            ForEach(CloudProviderProfile.all) { profile in
                Link(profile.displayName, destination: profile.permissionsURL)
            }
            Link("Microsoft 365", destination: LegalLinks.microsoftWorkApps)
        }
    }

    // MARK: - Updates

    private var hasActiveTransfers: Bool {
        downloads.hasOngoingJobs
            || shareManager.activeSessionsCount > 0
            || torrentShareManager.activeSessionsCount > 0
            || lanShareManager.activeTransfersCount > 0
    }

    private var localNetworkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.t("Nearby Devices"), systemImage: "network")
                .font(.headline)

            Toggle(L10n.t("Receive files on the local network"), isOn: Binding(
                get: { lanShareManager.receivingEnabled },
                set: { lanShareManager.setReceivingEnabled($0) }
            ))
            .toggleStyle(.switch)

            if !lanShareManager.trustedSenders.isEmpty {
                Button(L10n.t("Forget trusted devices")) {
                    lanShareManager.forgetTrustedSenders()
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.t("Name of this device"))
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack {
                    TextField(L10n.t("Name of this device"), text: $deviceNameDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveLANDeviceName)

                    Button(L10n.t("Save"), action: saveLANDeviceName)
                        .disabled(proposedDeviceName.isEmpty || proposedDeviceName == lanShareManager.deviceName)
                }
            }

            DisclosureGroup {
                let report = (["macOS · receive=\(lanShareManager.receivingEnabled) peers=\(lanShareManager.peers.count)"]
                              + lanShareManager.diagnostics).joined(separator: "\n")
                ScrollView {
                    Text(verbatim: report)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 170)
                Button(L10n.t("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                }
            } label: {
                Label("LAN · mDNS / TCP", systemImage: "waveform.path.ecg")
            }

            if let error = lanShareManager.discoveryError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardStyle()
        .onAppear { deviceNameDraft = lanShareManager.deviceName }
        .onChange(of: lanShareManager.deviceName) { _, name in deviceNameDraft = name }
    }

    private var proposedDeviceName: String {
        deviceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveLANDeviceName() {
        guard !proposedDeviceName.isEmpty, proposedDeviceName != lanShareManager.deviceName else { return }
        lanShareManager.setDeviceName(proposedDeviceName)
    }

    private var updatesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Label(L10n.t("Updates"), systemImage: "arrow.triangle.2.circlepath")
                            .font(.headline)
                        if updater.hasAvailableUpdate {
                            Circle()
                                .fill(Color(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255))
                                .frame(width: 7, height: 7)
                        }
                    }
                    Text(updateSubtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                Toggle(L10n.t("Check automatically"), isOn: $updater.automaticallyChecksForUpdates)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(!updater.isConfigured)

                Button {
                    updater.checkForUpdatesManually()
                } label: {
                    Text(updater.phase == .checking ? L10n.t("Checking…") : L10n.t("Check"))
                }
                .controlSize(.small)
                .disabled(!updater.isConfigured || updater.isBusy)
            }

            switch updater.phase {
            case .idle:
                EmptyView()

            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("Checking for a new version on GitHub…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .upToDate:
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(L10n.f("DownDone %@ is up to date.", updater.currentVersionString))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .available(let info):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.f("Version %@ is available", info.displayVersion))
                                .font(.callout.weight(.semibold))
                            if info.contentLength > 0 {
                                Text(L10n.f("Update size: %@", FileSizeFormatter.string(for: Int64(min(info.contentLength, UInt64(Int64.max))))))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 8)

                        Button {
                            if hasActiveTransfers && !info.isInformationOnly {
                                showingActiveTransfersUpdateConfirm = true
                            } else {
                                updater.installAvailableUpdate()
                            }
                        } label: {
                            Text(info.isInformationOnly ? L10n.t("Open Release") : L10n.t("Update and Restart"))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }

                    if let notes = info.releaseNotes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.08))
                )

            case .downloading(let downloaded, let total):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.t("Downloading update…"))
                            .font(.callout.weight(.medium))
                        Spacer()
                        if total > 0 {
                            let dlStr = FileSizeFormatter.string(for: Int64(min(downloaded, UInt64(Int64.max))))
                            let totalStr = FileSizeFormatter.string(for: Int64(min(total, UInt64(Int64.max))))
                            Text(L10n.f("%@ of %@", dlStr, totalStr))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Button(L10n.t("Cancel")) {
                            updater.cancelOngoingOperation()
                        }
                        .controlSize(.small)
                    }

                    if total > 0 {
                        ProgressView(value: Double(downloaded), total: Double(total))
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }

            case .extracting(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("Preparing update…"))
                        .font(.callout.weight(.medium))
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                }

            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("Installing update and restarting the app…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .error(let message):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .cardStyle()
    }

    private var updateSubtitleText: String {
        var parts = [L10n.f("Current version: %@", updater.currentVersionString)]
        if let lastChecked = updater.lastCheckedAt {
            parts.append(L10n.f("checked %@", lastChecked.listDisplayString))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Appearance

    private var appearanceCard: some View {
        let themeTitle = VStack(alignment: .leading, spacing: 2) {
            Label(L10n.t("Appearance"), systemImage: "paintbrush")
                .font(.headline)
            Text(L10n.t("System theme automatically matches your macOS appearance."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let themePicker = Picker(L10n.t("Theme"), selection: $appModel.themePreference) {
            ForEach(AppThemePreference.allCases) { preference in
                Text(preference.title).tag(preference)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        let closeTitle = VStack(alignment: .leading, spacing: 2) {
            Text(L10n.t("When closing window"))
                .font(.callout.weight(.medium))
            Text(L10n.t("Choose what happens when you close the main window."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let closePicker = Picker(L10n.t("When closing window"), selection: $appModel.closeBehavior) {
            ForEach(CloseBehavior.allCases) { behavior in
                Text(behavior.title).tag(behavior)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()

        return VStack(alignment: .leading, spacing: 14) {
            if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    themeTitle
                    themePicker
                        .frame(maxWidth: .infinity)
                }
            } else {
                HStack(spacing: 12) {
                    themeTitle
                    Spacer(minLength: 12)
                    themePicker
                        .frame(width: 250)
                }
            }

            Divider()

            if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    closeTitle
                    closePicker
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(spacing: 12) {
                    closeTitle
                    Spacer(minLength: 12)
                    closePicker
                        .frame(width: 220, alignment: .trailing)
                }
            }

            Divider()

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Quit after all downloads finish"))
                        .font(.callout.weight(.medium))
                    Text(L10n.t("Automatically close DownDone once all active downloads complete."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle(L10n.t("Quit after all downloads finish"), isOn: $downloads.quitAfterDownloads)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
        .cardStyle()
    }

    // MARK: - Language

    private var languageCard: some View {
        let titleBlock = VStack(alignment: .leading, spacing: 2) {
            Label(L10n.t("Language"), systemImage: "globe")
                .font(.headline)
            Text(L10n.t("Changes the interface language immediately without restarting."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let picker = Picker(L10n.t("Language"), selection: $localization.language) {
            ForEach(AppLanguage.allCases) { lang in
                Text(lang.nativeDisplayName).tag(lang)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()

        return Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    titleBlock
                    picker
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(spacing: 12) {
                    titleBlock
                    Spacer(minLength: 12)
                    picker
                        .frame(width: 220, alignment: .trailing)
                }
            }
        }
        .cardStyle()
    }

    // MARK: - Accounts

    private var previewCacheCard: some View {
        let usedBytes = previewCacheStats?.totalBytes ?? 0
        let maxBytes = previewCacheStats?.maxBytes ?? PreviewConstants.maxDiskCacheBytes
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(L10n.t("Preview Cache"), systemImage: "eye")
                        .font(.headline)
                    Text(
                        L10n.f(
                            "%@ of %@ used",
                            FileSizeFormatter.string(for: usedBytes),
                            FileSizeFormatter.string(for: maxBytes)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                Spacer(minLength: 12)
                Button {
                    guard !isClearingPreviewCache else { return }
                    isClearingPreviewCache = true
                    Task {
                        _ = await PreviewCache.shared.clearAll()
                        previewCacheStats = await PreviewCache.shared.stats()
                        isClearingPreviewCache = false
                    }
                } label: {
                    Text(L10n.t("Clear Preview Cache"))
                }
                .controlSize(.small)
                .disabled(isClearingPreviewCache || usedBytes == 0)
            }
            Text(L10n.t("Stores scaled images and PDF documents for faster reopening. Cleared automatically by LRU limit and never includes download history or credentials."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private var archiveCacheCard: some View {
        let usedBytes = archiveCacheStats?.totalBytes ?? 0
        let maxBytes = archiveCacheStats?.maxBytes ?? ArchiveConstants.maxIndexCacheBytes
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(L10n.t("Archive Catalog Cache"), systemImage: "doc.zipper")
                        .font(.headline)
                    Text(
                        L10n.f(
                            "%@ of %@ used",
                            FileSizeFormatter.string(for: usedBytes),
                            FileSizeFormatter.string(for: maxBytes)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                Spacer(minLength: 12)
                Button {
                    guard !isClearingArchiveCache else { return }
                    isClearingArchiveCache = true
                    Task {
                        _ = await ArchiveIndexCache.shared.clearAll()
                        archiveCacheStats = await ArchiveIndexCache.shared.stats()
                        isClearingArchiveCache = false
                    }
                } label: {
                    Text(L10n.t("Clear Archive Cache"))
                }
                .controlSize(.small)
                .disabled(isClearingArchiveCache || usedBytes == 0)
            }
            Text(L10n.t("Stores parsed ZIP/ZIP64 file catalogs for faster reopening. Cleared automatically by LRU limit (100 MB) and contains no extracted file contents or credentials."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private var accountsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L10n.t("Cloud Storage Connections"), systemImage: "cloud")
                    .font(.headline)

                Spacer()

                Button {
                    Task { await appModel.refreshRemotes() }
                } label: {
                    Label(L10n.t("Refresh"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(!appModel.isRcloneAvailable || appModel.isRefreshingRemotes)
            }

            if let remotesError = appModel.remotesError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(remotesError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            if appModel.isRefreshingRemotes && accountManager.accounts.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("Loading connections…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if accountManager.accounts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("No connections found."))
                        .font(.callout)
                    Text(L10n.t("Choose a provider. The connection will appear in the Storages section."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ForEach(Array(accountManager.accounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 {
                        Divider()
                            .padding(.leading, 48)
                    }
                    accountRow(account)
                }
            }

            if !accountManager.accounts.isEmpty {
                Divider()
            }

            HStack {
                Button {
                    appModel.navigate(to: .addStorage)
                } label: {
                    Label(L10n.t("Add Account"), systemImage: "plus")
                }
                .controlSize(.regular)
                .disabled(!appModel.isRcloneAvailable)
                .help(L10n.t("Add cloud account"))

                Spacer()
            }
        }
        .cardStyle()
    }

    private func accountRow(_ account: Account) -> some View {
        let backoff = accountManager.preflightBackoff(for: account)
        return Group {
            if let backoff {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    accountRowContent(
                        account,
                        activeBackoff: backoff.isActive(at: context.date) ? backoff : nil,
                        now: context.date
                    )
                }
            } else {
                accountRowContent(account, activeBackoff: nil, now: Date())
            }
        }
    }

    private func accountRowContent(
        _ account: Account,
        activeBackoff: CloudPreflightBackoffState?,
        now: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                    ProviderIcon(providerID: account.providerID, size: 20)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .font(.body.weight(.medium))
                    Text(accountManager.providerDisplayName(for: account.providerID))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 7) {
                    statusView(for: account, activeBackoff: activeBackoff, now: now)

                    HStack(spacing: 8) {
                        Button(L10n.t("Check")) {
                            Task {
                                await viewModel.check(account, using: accountManager)
                            }
                        }
                        .controlSize(.small)
                        .disabled(viewModel.status(for: account) == .checking || activeBackoff != nil)

                        if isCloudProvider(account.providerID) {
                            if activeBackoff?.lastFailure == .invalidGrant {
                                Button(L10n.t("Reconnect")) {
                                    reconnectingAccount = account
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button(L10n.t("Reconnect")) {
                                    reconnectingAccount = account
                                }
                                .controlSize(.small)
                            }
                        } else if account.isDeletable {
                            Button(L10n.t("Rename")) {
                                renameDraft = account.displayName
                                renamingAccount = account
                            }
                            .controlSize(.small)
                        }

                        if account.isDeletable {
                            Button {
                                deleteAccount(account)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderless)
                            .help(L10n.t("Remove connection"))
                        }
                    }
                }
            }

            if let activeBackoff {
                PreflightBackoffNotice(state: activeBackoff, compact: true, referenceDate: now)
            }

            if case .failure(let message) = viewModel.status(for: account) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    if looksLikeAuthorizationFailure(message) {
                        Text(L10n.t("Check account access or reconnect it."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusView(
        for account: Account,
        activeBackoff: CloudPreflightBackoffState?,
        now: Date
    ) -> some View {
        if viewModel.status(for: account) == .checking {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(L10n.t("Checking…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let activeBackoff {
            let remaining = activeBackoff.remainingSeconds(at: now)
            let formatted = CloudCredentialUnavailableError.formattedRetryInterval(
                TimeInterval(remaining)
            )
            StatusBadge(color: .orange, text: L10n.f("Retry in %@", formatted))
                .monospacedDigit()
        } else {
            switch viewModel.status(for: account) {
            case .idle:
                StatusBadge(color: .secondary, text: L10n.t("Not checked"))
            case .checking:
                EmptyView()
            case .success:
                StatusBadge(color: .green, text: L10n.t("Connected"))
            case .failure:
                StatusBadge(color: .red, text: L10n.t("Error"))
            }
        }
    }

    private func deleteAccount(_ account: Account) {
        guard account.isDeletable else { return }

        if downloads.hasUnfinishedJobs(accountID: account.id) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.t("Cannot Remove Connection")
            alert.informativeText = L10n.t("There are active or queued downloads for this account. Wait for them to finish or cancel them first.")
            alert.addButton(withTitle: L10n.t("OK"))
            alert.runModal()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.f("Remove connection “%@”?", account.displayName)
        alert.informativeText = L10n.t("The account will be disconnected from the app. Files on your computer and in the cloud will remain untouched.")
        alert.addButton(withTitle: L10n.t("Cancel"))
        let deleteButton = alert.addButton(withTitle: L10n.t("Remove"))
        deleteButton.hasDestructiveAction = true

        guard alert.runModal() == .alertSecondButtonReturn else { return }

        Task { @MainActor in
            do {
                try await accountManager.deleteAccount(account)
                viewModel.reset(account: account)
                await appModel.handleAccountDeleted(account)
            } catch {
                let errorAlert = NSAlert()
                errorAlert.messageText = L10n.t("Failed to Remove Connection")
                errorAlert.informativeText = error.localizedDescription
                errorAlert.addButton(withTitle: L10n.t("OK"))
                errorAlert.runModal()
            }
        }
    }

    private func looksLikeAuthorizationFailure(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return ["unauthorized", "401", "invalid_grant", "token", "auth"].contains {
            lowered.contains($0)
        }
    }

    // MARK: - Rename & reconnect

    private func isCloudProvider(_ providerID: ProviderID) -> Bool {
        CloudProviderProfile.all.contains { $0.providerID == providerID }
    }

    private func checkableAccounts(_ accounts: [Account]) -> [Account] {
        appModel.isRcloneAvailable ? accounts : accounts.filter { $0.source == .localFolder }
    }

    private func cloudProfile(for providerID: ProviderID) -> CloudProviderProfile? {
        CloudProviderProfile.all.first { $0.providerID == providerID }
    }

    private func renameSheet(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("Rename Connection"))
                .font(.headline)
            TextField(L10n.t("Name"), text: $renameDraft)
                .textFieldStyle(.roundedBorder)
            Text(L10n.t("Download history will remain linked to this connection."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L10n.t("Cancel")) {
                    renamingAccount = nil
                }
                Button(L10n.t("Rename")) {
                    let draft = renameDraft
                    renamingAccount = nil
                    do {
                        try accountManager.renameAccount(account, to: draft)
                    } catch {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = L10n.t("Rename Failed")
                        alert.informativeText = error.localizedDescription
                        alert.addButton(withTitle: L10n.t("OK"))
                        alert.runModal()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(renameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func reconnectSheet(_ account: Account) -> some View {
        Group {
            if let profile = cloudProfile(for: account.providerID) {
                AddCloudAccountView(
                    profile: profile,
                    existingAccount: account,
                    onSaved: { reconnected in
                        Task {
                            await appModel.handleAccountReconnected(reconnected)
                            await viewModel.check(reconnected, using: accountManager)
                        }
                    }
                )
                .environmentObject(appModel)
                .environmentObject(accountManager)
            }
        }
    }

    // MARK: - Security note

    private func migrationWarningCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key.slash")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("Keychain Connection Migration"))
                    .font(.caption.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.08))
        )
    }
}
