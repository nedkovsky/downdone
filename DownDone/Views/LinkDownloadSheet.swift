import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Компактное окно подготовки загрузки по ссылке (этап 8).
/// Открывается кнопкой «Вставить» из сайдбара или пунктом меню; URL подставляется
/// из буфера или вводится вручную. Загрузка не начинается автоматически.
struct LinkDownloadSheet: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var viewModel: LinkDownloadViewModel
    @FocusState private var urlFieldFocused: Bool
    @State private var showingBrowser = false
    @State private var showingTorrentPrivacyNotice = false
    @State private var pendingTorrentDownload = false
    @State private var trackerDraft = ""
    @State private var webSeedDraft = ""
    @State private var isAdvancedSourcesExpanded = false

    private let initialTorrentURL: URL?

    init(
        registry: ProviderRegistry,
        initialURLString: String? = nil,
        initialTorrentURL: URL? = nil
    ) {
        self.initialTorrentURL = initialTorrentURL
        _viewModel = StateObject(
            wrappedValue: LinkDownloadViewModel(
                registry: registry,
                initialText: initialURLString
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            urlField
            stateContent
            Divider()
            destinationPicker
            footerButtons
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            if let initialTorrentURL {
                viewModel.loadTorrentFile(initialTorrentURL)
                viewModel.refreshExistingTorrentSession(using: downloads)
                return
            }
            // URL из буфера уже передан в ViewModel в момент нажатия «Вставить».
            // Если его нет — сразу фокус в поле для ручного ввода.
            let isEmpty = viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isEmpty {
                urlFieldFocused = true
            } else if viewModel.phase == .idle {
                viewModel.startResolve()
            }
            viewModel.refreshExistingTorrentSession(using: downloads)
        }
        .onChange(of: viewModel.torrentMetadata?.infoHash) { _, _ in
            trackerDraft = ""
            webSeedDraft = ""
            isAdvancedSourcesExpanded = false
            viewModel.refreshExistingTorrentSession(using: downloads)
        }
        .onChange(of: viewModel.destinationDirectory) { _, _ in
            viewModel.refreshExistingTorrentSession(using: downloads)
        }
        .onDisappear {
            // Закрытие окна: отменяем незавершённый резолв и получение
            // метаданных, ничего не создаём.
            viewModel.reset(clearText: false)
        }
        .onDrop(of: [.fileURL, .url, .text], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .alert("BitTorrent", isPresented: $showingTorrentPrivacyNotice) {
            Button(L10n.t("Cancel"), role: .cancel) {
                pendingTorrentDownload = false
            }
            Button(L10n.t("Continue")) {
                TorrentSettings.acknowledgePrivacyNotice()
                pendingTorrentDownload = false
                performDownload()
            }
        } message: {
            Text(TorrentSettings.privacyNoticeText)
        }
        .sheet(isPresented: $showingBrowser) {
            BrowserDownloadView(
                manager: appModel.browserManager,
                preferredDestinationDirectory: viewModel.destinationDirectory,
                onDismiss: {
                    showingBrowser = false
                },
                onDownloadStarted: {
                    showingBrowser = false
                    viewModel.reset(clearText: false)
                    appModel.showingLinkSheet = false
                    appModel.navigate(to: .activeDownloads)
                    dismiss()
                }
            )
            .environmentObject(downloads)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(L10n.t("Download from Link"), systemImage: "link")
                .font(.headline)
            Spacer()
            if viewModel.isResolving {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    // MARK: - URL field

    private var urlField: some View {
        HStack(spacing: 8) {
            TextField(L10n.t("Link, magnet, or open a .torrent…"), text: $viewModel.linkText)
                .textFieldStyle(.roundedBorder)
                .focused($urlFieldFocused)
                .onSubmit {
                    viewModel.startResolve()
                }

            if !viewModel.linkText.isEmpty {
                Button {
                    viewModel.linkText = ""
                    viewModel.reset(clearText: true)
                    urlFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Clear field"))
            }

            Button {
                viewModel.startResolve()
            } label: {
                Text(L10n.t("Check"))
            }
            .disabled(
                viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || viewModel.isResolving
            )

            Button {
                chooseLocalTorrentFile()
            } label: {
                Label(".torrent", systemImage: "doc.badge.plus")
            }
            .help(L10n.t("Open torrent file"))
            .accessibilityLabel(L10n.t("Open torrent file"))
            .disabled(viewModel.isResolving)
        }
    }

    private func chooseLocalTorrentFile() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("Open torrent file")
        panel.prompt = L10n.t("Open")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        if let type = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        viewModel.loadTorrentFile(url)
        viewModel.refreshExistingTorrentSession(using: downloads)
    }

    // MARK: - State content (компактная карточка)

    @ViewBuilder
    private var stateContent: some View {
        switch viewModel.phase {
        case .idle:
            if viewModel.linkText.isEmpty {
                Text(L10n.t("Copy a link or magnet and click “Paste” — it will be filled in automatically. You can open a local .torrent using “Torrent…” in the sidebar or by dragging it into this window."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .resolving:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(viewModel.torrentStatusText ?? L10n.t("Detecting provider and fetching metadata…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if viewModel.torrentStatusText != nil {
                    Button(L10n.t("Cancel")) {
                        viewModel.cancelTorrentFetch()
                    }
                    .controlSize(.small)
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    if let pageURL = viewModel.resolutionDisposition?.browserPageURL {
                        Button {
                            openBrowserURL(pageURL)
                        } label: {
                            Label(L10n.t("Open in Browser"), systemImage: "safari")
                        }
                        .controlSize(.small)
                    }
                    if !viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            copyEnteredLink()
                        } label: {
                            Label(L10n.t("Copy Link"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }
                    if case .networkUnavailable = viewModel.resolutionDisposition {
                        Button(L10n.t("Try Again")) {
                            viewModel.startResolve()
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
        case .resolved:
            resolvedCard
        }
    }

    @ViewBuilder
    private var resolvedCard: some View {
        if let folder = viewModel.yandexFolder {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(folder.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                    Text(L10n.t("Yandex Disk public folder · downloads in full"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }
            .padding(10)
            .background(cardBackground)
        } else if viewModel.torrentMetadata != nil {
            torrentCard
        } else if let collection = viewModel.mediaCollection {
            mediaCollectionCard(collection)
        } else if viewModel.mediaMetadata != nil {
            mediaCard
        } else if let link = viewModel.resolvedLink {
            if let webPage = viewModel.webPageLink {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "safari")
                            .foregroundStyle(.secondary)
                        Text(webPage.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                    }
                    Text(link.metadata["domain"] ?? webPage.normalizedURL.host ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(link.metadata["browserMessage"] ?? CloudLinkErrorClassifier.defaultBrowserGuidance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button {
                            openBrowser(webPage)
                        } label: {
                            Label(L10n.t("Open in Browser"), systemImage: "safari")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            copyEnteredLink()
                        } label: {
                            Label(L10n.t("Copy Link"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardBackground)
            } else if link.providerID == .p2pShare {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(link.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(L10n.t("Direct P2P Transfer"))
                            Text("·")
                            Text(L10n.t("E2E encrypted"))
                            if let domain = link.metadata["domain"] {
                                Text("·")
                                Text(domain)
                                    .lineLimit(1)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text(L10n.t("Files are transferred directly from the sender to your disk without server storage. Names and sizes will appear after clicking “Download”."))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)
                }
                .padding(10)
                .background(cardBackground)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    Image(nsImage: FileIconProvider.icon(
                        forName: link.name,
                        isDirectory: false,
                        mimeType: link.metadata["contentType"]
                    ))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(link.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        HStack(spacing: 6) {
                            Text(providerTitle(for: link.providerID))
                            if let size = link.size {
                                Text("·")
                                Text(FileSizeFormatter.string(for: size))
                            }
                            if let domain = link.metadata["domain"] {
                                Text("·")
                                Text(domain)
                                    .lineLimit(1)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)
                }
                .padding(10)
                .background(cardBackground)
            }
        }
    }

    // MARK: - Torrent card

    @ViewBuilder
    private var torrentCard: some View {
        if let metadata = viewModel.torrentMetadata {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: metadata.isPrivate ? "lock.doc" : "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 26))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(metadata.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        HStack(spacing: 6) {
                            Text("BitTorrent")
                            Text("·")
                            Text(FileSizeFormatter.string(for: metadata.totalSize))
                            Text("·")
                            Text(ItemCountFormatter.string(metadata.fileCount))
                            if metadata.isPrivate {
                                Text("·")
                                Text("private")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        Text("info hash: \(metadata.shortInfoHash)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }

                    Spacer(minLength: 0)
                }

                if let existingSession = viewModel.existingTorrentSession {
                    torrentExistingSessionBanner(existingSession)
                }

                TorrentSelectionView(viewModel: viewModel)

                DisclosureGroup(
                    L10n.t("Trackers & Web Seeds (Advanced)"),
                    isExpanded: $isAdvancedSourcesExpanded
                ) {
                    torrentAdvancedSourcesContent
                        .padding(.top, 6)
                }
                .font(.caption.weight(.medium))

                ForEach(viewModel.torrentWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(L10n.t("BitTorrent downloads data in pieces: partial fragments of unselected files may appear alongside selected ones. They are not removed automatically to preserve resume support."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(cardBackground)
        }
    }

    @ViewBuilder
    private func torrentExistingSessionBanner(_ session: TorrentExistingSessionMatch) -> some View {
        switch session {
        case .matchingJob(let existingJob):
            if existingJob.status.isActive || existingJob.status == .queued {
                sessionNoticeContainer(color: .blue) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.blue)
                            .padding(.top, 1)
                        Text(L10n.t("This torrent is already active or queued in this folder."))
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                sessionNoticeContainer(color: .orange) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text(L10n.t("An incomplete session for this torrent already exists in this folder."))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Button {
                            if downloads.resumeOrRetryExistingTorrent(jobID: existingJob.id) {
                                viewModel.reset(clearText: false)
                                appModel.showingLinkSheet = false
                                dismiss()
                            } else {
                                viewModel.refreshExistingTorrentSession(using: downloads)
                            }
                        } label: {
                            Label(L10n.t("Resume Existing Task"), systemImage: "play.circle")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

        case .externalControlFile:
            sessionNoticeContainer(color: .orange) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(L10n.t("An incomplete aria2 session for this torrent was found in this folder."))
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Toggle(
                        L10n.t("Continue existing session in this folder"),
                        isOn: $viewModel.confirmResumeExternalTorrentSession
                    )
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }
            }

        case .conflictingControlFile:
            sessionNoticeContainer(color: .red) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                        .padding(.top, 1)
                    Text(L10n.t("This folder already contains an incomplete aria2 session for a different torrent. Choose another folder."))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func sessionNoticeContainer<Content: View>(
        color: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(color.opacity(0.28))
            )
    }

    @ViewBuilder
    private var torrentAdvancedSourcesContent: some View {
        if !viewModel.canAddExtraTorrentSources {
            Text(L10n.t("Extra trackers and web seeds are disabled for private torrents."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Extra Trackers"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("https://tracker.example/announce", text: $trackerDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit { submitExtraTracker() }
                        Button(L10n.t("Add")) {
                            submitExtraTracker()
                        }
                        .controlSize(.small)
                        .disabled(trackerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !viewModel.extraTrackers.isEmpty {
                        extraSourceList(viewModel.extraTrackers) { tracker in
                            viewModel.removeExtraTracker(tracker)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Extra Web Seeds"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("https://mirror.example/files/", text: $webSeedDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit { submitExtraWebSeed() }
                        Button(L10n.t("Add")) {
                            submitExtraWebSeed()
                        }
                        .controlSize(.small)
                        .disabled(webSeedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !viewModel.extraWebSeeds.isEmpty {
                        extraSourceList(viewModel.extraWebSeeds) { webSeed in
                            viewModel.removeExtraWebSeed(webSeed)
                        }
                    }
                }

                if let error = viewModel.extraNetworkInputError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func extraSourceList(
        _ items: [String],
        onRemove: @escaping (String) -> Void
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 6) {
                        Text(item)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button {
                            onRemove(item)
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Remove"))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.45))
                    )
                }
            }
        }
        .frame(maxHeight: 84)
    }

    private func submitExtraTracker() {
        if viewModel.addExtraTracker(trackerDraft) {
            trackerDraft = ""
        }
    }

    private func submitExtraWebSeed() {
        if viewModel.addExtraWebSeed(webSeedDraft) {
            webSeedDraft = ""
        }
    }

    // MARK: - Media card

    @ViewBuilder
    private var mediaCard: some View {
        if let metadata = viewModel.mediaMetadata {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    if let image = viewModel.thumbnailImage {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 112, height: 63)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 112, height: 63)
                            .overlay(
                                Image(systemName: metadata.platform.systemImage)
                                    .foregroundStyle(.secondary)
                            )
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(metadata.title)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        HStack(spacing: 6) {
                            Text(metadata.platform.title)
                            if let duration = metadata.duration {
                                Text("·")
                                Text(MediaDurationFormatter.string(duration))
                            }
                            if let size = viewModel.estimatedSizeText {
                                Text("·")
                                Text(size)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if let author = metadata.author {
                            Text(author)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)
                }

                if metadata.isLive {
                    Picker(L10n.t("Live recording duration"), selection: $viewModel.mediaOptions.liveRecordingMinutes) {
                        ForEach(MediaDownloadOptions.liveDurations, id: \.self) { minutes in
                            Text(L10n.f("%lld min", minutes)).tag(minutes)
                        }
                    }
                }

                Picker(L10n.t("Mode"), selection: $viewModel.mediaOptions.mode) {
                    ForEach(MediaMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if viewModel.mediaOptions.mode == .video {
                    videoOptions
                } else {
                    audioOptions
                }

                MediaExportOptionsView(metadata: metadata, options: $viewModel.mediaOptions)

                if let error = viewModel.mediaSelectionError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = viewModel.mediaNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(viewModel.mediaWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                cookieRow(metadata.platform)
            }
            .padding(10)
            .background(cardBackground)
        }
    }

    private func mediaCollectionCard(_ collection: MediaCollection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(collection.title).font(.headline).lineLimit(2)
            HStack {
                Button(L10n.t("Select All")) { viewModel.selectedMediaIDs = Set(collection.items.map(\.id)) }
                Button(L10n.t("Deselect All")) { viewModel.selectedMediaIDs.removeAll() }
                Spacer()
                Text("\(viewModel.selectedMediaIDs.count) / \(collection.items.count)").monospacedDigit()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(collection.items) { item in
                        Toggle(isOn: Binding(
                            get: { viewModel.selectedMediaIDs.contains(item.id) },
                            set: { selected in
                                if selected { viewModel.selectedMediaIDs.insert(item.id) }
                                else { viewModel.selectedMediaIDs.remove(item.id) }
                            }
                        )) {
                            Label(item.title, systemImage: item.photoIndex == nil ? "film" : "photo")
                                .lineLimit(1).help(item.title)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200)
            if collection.nextIndex != nil {
                HStack {
                    Button(L10n.t("Load more")) { Task { await viewModel.loadMoreMedia() } }
                        .disabled(viewModel.collectionPageLoading)
                    if viewModel.collectionPageLoading { ProgressView().controlSize(.small) }
                }
            }
            if let error = viewModel.collectionPageError {
                Text(error).foregroundStyle(.secondary).font(.caption)
            }
        }
        .padding(10)
        .background(cardBackground)
    }

    private var videoOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(L10n.t("Quality"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 74, alignment: .leading)

                Picker(L10n.t("Quality"), selection: Binding(
                    get: { viewModel.selectedQualityToken },
                    set: { viewModel.selectQualityToken($0) }
                )) {
                    ForEach(viewModel.mediaQualityOptions) { option in
                        Text(option.title).tag(option.height.map(String.init) ?? "best")
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                Text(L10n.t("Format"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 74, alignment: .leading)

                Picker(L10n.t("Format"), selection: Binding(
                    get: { viewModel.mediaOptions.container },
                    set: { viewModel.selectContainer($0) }
                )) {
                    ForEach(viewModel.availableContainers, id: \.self) { container in
                        Text(container.title).tag(container)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var audioOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(L10n.t("Audio"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 74, alignment: .leading)

                Picker(L10n.t("Audio"), selection: Binding(
                    get: { viewModel.mediaOptions.audioFormat },
                    set: { viewModel.selectAudioFormat($0) }
                )) {
                    ForEach(MediaAudioFormat.allCases, id: \.self) { format in
                        Text(format.title).tag(format)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if viewModel.mediaOptions.audioFormat == .mp3 {
                HStack(spacing: 10) {
                    Text(L10n.t("Bitrate"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 74, alignment: .leading)

                    Picker(L10n.t("Bitrate"), selection: Binding(
                        get: { viewModel.mediaOptions.mp3Bitrate },
                        set: { viewModel.selectMP3Bitrate($0) }
                    )) {
                        ForEach(MediaDownloadOptions.mp3Bitrates, id: \.self) { bitrate in
                            Text(L10n.f("%lld kbps", bitrate)).tag(bitrate)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func cookieRow(_ platform: MediaPlatform) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.t("Authorization"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(viewModel.hasCookies ? L10n.t("Replace cookies…") : L10n.t("Import cookies…")) {
                    importCookies()
                }
                .controlSize(.small)
                if viewModel.hasCookies {
                    Button(L10n.t("Remove")) {
                        viewModel.removeCookies()
                    }
                    .controlSize(.small)
                }
                Button(L10n.t("Check")) {
                    viewModel.refreshCookieState()
                }
                .controlSize(.small)
            }
            if let status = viewModel.cookieStatus {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                Text(L10n.f("Only on your action. Cookies are stored in Keychain separately for %@ and are never saved to history or logs.", platform.title))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func importCookies() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("Netscape format cookies file")
        panel.message = L10n.t("Select a cookies.txt file exported for this platform. The file will be stored in Keychain.")
        panel.prompt = L10n.t("Import")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        viewModel.importCookies(from: url)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private func providerTitle(for providerID: ProviderID) -> String {
        appModel.registry.provider(for: providerID)?.displayName ?? providerID.rawValue
    }

    // MARK: - Destination

    private var destinationPicker: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.t("Destination Folder"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(viewModel.destinationDirectory.path)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(viewModel.destinationDirectory.path)
            }
            Spacer()
            Button(L10n.t("Change…")) {
                chooseDestination()
            }
            .controlSize(.small)
        }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("Choose Download Folder")
        panel.prompt = L10n.t("Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = viewModel.destinationDirectory
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.destinationDirectory = url
        }
    }

    // MARK: - Footer

    private var canConfirmDownload: Bool {
        guard viewModel.canDownload else { return false }
        if viewModel.isTorrent, let existing = viewModel.existingTorrentSession {
            switch existing {
            case .conflictingControlFile, .matchingJob:
                return false
            case .externalControlFile:
                return viewModel.confirmResumeExternalTorrentSession
            }
        }
        return true
    }

    private var footerButtons: some View {
        HStack(spacing: 10) {
            Spacer()
            Button(L10n.t("Cancel")) {
                viewModel.reset(clearText: false)
                dismiss()
            }
                .keyboardShortcut(.cancelAction)

            Button {
                download()
            } label: {
                Label(L10n.t("Download"), systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canConfirmDownload)
            .help(canConfirmDownload ? L10n.t("Add download to queue") : L10n.t("Identify a file, video, or select torrent files first"))
        }
    }

    private func download() {
        if viewModel.isTorrent, !TorrentSettings.privacyNoticeAcknowledged() {
            pendingTorrentDownload = true
            showingTorrentPrivacyNotice = true
            return
        }
        performDownload()
    }

    private func performDownload() {
        let requests = viewModel.buildDownloadRequests()
        guard !requests.isEmpty else { return }
        downloads.enqueue(requests)
        viewModel.reset(clearText: false)
        appModel.showingLinkSheet = false
        dismiss()
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        if let fileProvider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) {
            fileProvider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else { return }
                if url.pathExtension.lowercased() == "torrent" {
                    Task { @MainActor in
                        viewModel.loadTorrentFile(url)
                    }
                }
            }
            return true
        }
        if let urlProvider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        }) {
            urlProvider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    viewModel.linkText = url.absoluteString
                    viewModel.startResolve()
                }
            }
            return true
        }
        if let textProvider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.text.identifier)
        }) {
            textProvider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                Task { @MainActor in
                    let trimmed = LinkClipboardExtractor.urlFromText(text)?.absoluteString
                        ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    viewModel.linkText = trimmed
                    viewModel.startResolve()
                }
            }
            return true
        }
        return false
    }

    private func copyEnteredLink() {
        let trimmed = viewModel.linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(trimmed, forType: .string)
    }

    private var mediaDescription: String {
        guard let metadata = viewModel.mediaMetadata else { return "" }
        var parts = [metadata.platform.title]
        if let author = metadata.author { parts.append(author) }
        return parts.joined(separator: " · ")
    }

    private func openBrowser(_ link: ResolvedLink) {
        openBrowserURL(link.normalizedURL)
    }

    private func openBrowserURL(_ targetURL: URL) {
        guard CloudLinkErrorClassifier.sanitizePageURL(targetURL) != nil else { return }
        showingBrowser = true
        Task {
            await appModel.browserManager.open(
                url: targetURL,
                sourcePage: targetURL,
                allowInsecureHTTP: targetURL.scheme?.lowercased() == "http"
            )
        }
    }
}
