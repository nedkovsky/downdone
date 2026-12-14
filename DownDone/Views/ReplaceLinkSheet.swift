import SwiftUI

struct ReplaceLinkSheet: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var accountManager: AccountManager
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss

    let job: DownloadJob

    @State private var candidateLinkText: String = ""
    @State private var browserSourcePageURL: String? = nil
    @State private var browserSuggestedName: String? = nil
    @State private var isCapabilitySecret: Bool = false
    @State private var activeBrowserSessionID: UUID? = nil
    @State private var showingBrowser = false

    @State private var isVerifying = false
    @State private var isCommitting = false
    @State private var verifiedSession: DownloadManager.LinkReplacementVerifySession? = nil
    @State private var ambiguousFilenameWarning: Bool = false
    @State private var errorMessage: String? = nil
    @State private var showRestartConfirmation = false

    private var initialPageURL: URL? {
        if let page = job.metadata["sourcePage"], let url = URL(string: page), !page.isEmpty {
            return url
        }
        if let direct = URL(string: job.sourcePath),
           ["http", "https"].contains(direct.scheme?.lowercased() ?? "") {
            return direct
        }
        return URL(string: candidateLinkText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Divider()
            jobSummaryCard
            inputSection

            if let errorMessage {
                statusBanner(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    title: L10n.t("Verification Failed"),
                    message: errorMessage
                )
            }

            if ambiguousFilenameWarning {
                statusBanner(
                    icon: "exclamationmark.circle.fill",
                    color: .orange,
                    title: L10n.t("Filename Differs"),
                    message: L10n.f(
                        "The browser offered “%@”, which differs from “%@”. Review carefully before continuing.",
                        browserSuggestedName ?? "",
                        job.name
                    )
                )
            }

            if let session = verifiedSession {
                verificationOutcomeView(session)
            }

            Spacer(minLength: 0)
            footerActions
        }
        .padding(20)
        .frame(width: 580, height: 500)
        .onAppear {
            if candidateLinkText.isEmpty,
               let page = job.metadata["sourcePage"],
               !page.isEmpty {
                candidateLinkText = page
            }
        }
        .sheet(isPresented: $showingBrowser) {
            BrowserDownloadView(
                manager: appModel.browserManager,
                onDismiss: {
                    if let sid = activeBrowserSessionID {
                        downloads.cancelBrowserReplacementSession(sessionID: sid)
                        activeBrowserSessionID = nil
                    }
                    showingBrowser = false
                },
                onReplacementCaptured: { candidateURL, suggestedName, sourcePage in
                    let sid = activeBrowserSessionID
                    activeBrowserSessionID = nil
                    showingBrowser = false
                    Task {
                        await evaluateBrowserCapture(
                            sessionID: sid,
                            candidateURL: candidateURL,
                            suggestedName: suggestedName,
                            sourcePage: sourcePage
                        )
                    }
                }
            )
            .environmentObject(downloads)
        }
        .confirmationDialog(
            L10n.t("Restart Download from Scratch?"),
            isPresented: $showRestartConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("Restart from Scratch"), role: .destructive) {
                Task { await performRestartFromScratch() }
            }
            Button(L10n.t("Cancel"), role: .cancel) {}
        } message: {
            Text(restartConfirmationMessage)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("Replace Download Link"))
                    .font(.title3.weight(.semibold))
                Text(L10n.t("Provide a new link for the existing task. Progress will only be resumed after strict identity verification."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var jobSummaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(nsImage: FileIconProvider.icon(for: job))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(job.displayDestination)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if job.bytesDownloaded > 0,
                   let saved = DownloadFormatter.bytes(job.bytesDownloaded) {
                    Text(L10n.f("%@ saved", saved))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("New Link"))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("https://...", text: $candidateLinkText)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isVerifying || isCommitting)
                    .onChange(of: candidateLinkText) { _, _ in
                        verifiedSession = nil
                        errorMessage = nil
                        ambiguousFilenameWarning = false
                    }

                Button {
                    Task { await openBrowserForReplacement() }
                } label: {
                    Label(L10n.t("Open Browser"), systemImage: "safari")
                }
                .disabled(isVerifying || isCommitting)
            }
        }
    }

    @ViewBuilder
    private func verificationOutcomeView(_ session: DownloadManager.LinkReplacementVerifySession) -> some View {
        switch session.outcome {
        case .verifiedDirectResume(_, _, let offset, let wireBytes, _):
            let offsetText = DownloadFormatter.bytes(offset) ?? "\(offset) B"
            let verifyWireText = DownloadFormatter.bytes(wireBytes) ?? "\(wireBytes) B"
            statusBanner(
                icon: "checkmark.seal.fill",
                color: .green,
                title: L10n.t("Identity Verified — Ready to Resume"),
                message: offset > 0
                    ? L10n.f("Resuming from %@ (verification read: %@).", offsetText, verifyWireText)
                    : L10n.t("Source validated. Ready to download from the beginning.")
            )

        case .requiresPrefixVerification(let prefixLen, _, _, _):
            let prefixText = DownloadFormatter.bytes(prefixLen) ?? "\(prefixLen) B"
            VStack(alignment: .leading, spacing: 8) {
                statusBanner(
                    icon: "magnifyingglass.circle.fill",
                    color: .blue,
                    title: L10n.t("Prefix Verification Required"),
                    message: L10n.f(
                        "The server did not provide a matching cloud hash or strong same-origin ETag. Confirm reading %@ from the new link to verify SHA-256 integrity of your local partial file before resuming.",
                        prefixText
                    )
                )
                HStack {
                    Button {
                        Task { await runVerification(allowFullPrefixRead: true) }
                    } label: {
                        Label(L10n.t("Verify Prefix & Resume"), systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isVerifying || isCommitting)
                }
            }

        case .mismatch(let reason):
            incompatibleCard(
                title: L10n.t("File Identity Mismatch"),
                reason: reason
            )

        case .rangeUnsupported(let reason):
            incompatibleCard(
                title: L10n.t("Byte-Range Resume Unsupported"),
                reason: reason
            )

        case .incompatiblePartialState(let reason):
            incompatibleCard(
                title: L10n.t("Incompatible Partial State"),
                reason: reason
            )

        case .browserRequired(_, let pageURL, let message):
            VStack(alignment: .leading, spacing: 8) {
                statusBanner(
                    icon: "safari.fill",
                    color: .orange,
                    title: L10n.t("Browser Confirmation Required"),
                    message: message
                )
                if let pageURL {
                    Button {
                        candidateLinkText = pageURL.absoluteString
                        Task { await openBrowserForReplacement(urlOverride: pageURL) }
                    } label: {
                        Label(L10n.t("Open in Built-in Browser"), systemImage: "safari")
                    }
                }
            }

        case .policyBlocked(let reason), .networkUnavailable(let reason):
            statusBanner(
                icon: "xmark.octagon.fill",
                color: .red,
                title: L10n.t("Cannot Use Link"),
                message: reason
            )
        }
    }

    private func incompatibleCard(title: String, reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            statusBanner(
                icon: "exclamationmark.triangle.fill",
                color: .orange,
                title: title,
                message: reason
            )
            Text(L10n.t("Auto-resume was blocked to protect your partial file. You can explicitly restart the download into an isolated staging file."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func statusBanner(icon: String, color: Color, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(color.opacity(0.25))
        )
    }

    private var restartConfirmationMessage: String {
        let totalText = job.displayTotalBytes.flatMap(DownloadFormatter.bytes) ?? L10n.t("the full file")
        return L10n.f(
            "This resets progress to 0 and downloads %@ into a separate staging file. Existing partial data and destination files remain untouched until completion.",
            totalText
        )
    }

    private var canCommitVerifiedResume: Bool {
        guard let session = verifiedSession else { return false }
        if case .verifiedDirectResume = session.outcome {
            return true
        }
        return false
    }

    private var canOfferRestartFromScratch: Bool {
        guard !candidateLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        guard let session = verifiedSession else { return false }
        switch session.outcome {
        case .mismatch, .rangeUnsupported, .incompatiblePartialState:
            return true
        case .verifiedDirectResume:
            return ambiguousFilenameWarning
        default:
            return false
        }
    }

    private var footerActions: some View {
        HStack {
            if canOfferRestartFromScratch {
                Button(L10n.t("Restart from Scratch")) {
                    showRestartConfirmation = true
                }
                .disabled(isVerifying || isCommitting)
            }

            Spacer()

            Button(L10n.t("Cancel")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            if canCommitVerifiedResume {
                Button {
                    Task { await commitVerifiedResume() }
                } label: {
                    if isCommitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.t("Resume Download"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isVerifying || isCommitting)
                .keyboardShortcut(.defaultAction)
            } else {
                Button {
                    Task { await runVerification(allowFullPrefixRead: false) }
                } label: {
                    if isVerifying {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.t("Verify Link"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    isVerifying || isCommitting
                        || candidateLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func accountChecker() -> (String) -> Bool {
        let validIDs = Set(accountManager.accounts.map(\.id))
        return { id in validIDs.contains(id) }
    }

    private func runVerification(allowFullPrefixRead: Bool) async {
        isVerifying = true
        errorMessage = nil
        defer { isVerifying = false }

        do {
            let session = try await downloads.verifyReplacementLink(
                jobID: job.id,
                candidateURLString: candidateLinkText,
                sourcePageURL: browserSourcePageURL,
                isCapabilitySecretURL: isCapabilitySecret,
                allowFullPrefixRead: allowFullPrefixRead,
                accountExists: accountChecker()
            )
            verifiedSession = session
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func commitVerifiedResume() async {
        guard let session = verifiedSession else { return }
        isCommitting = true
        errorMessage = nil
        defer { isCommitting = false }

        do {
            _ = try await downloads.commitVerifiedReplacement(
                session: session,
                autoResume: true,
                accountExists: accountChecker()
            )
            appModel.selection = .activeDownloads
            appModel.goHome()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performRestartFromScratch() async {
        isCommitting = true
        errorMessage = nil
        defer { isCommitting = false }

        do {
            _ = try await downloads.restartJobWithNewLink(
                jobID: job.id,
                candidateURLString: candidateLinkText,
                confirmedByUser: true,
                sourcePageURL: browserSourcePageURL,
                isCapabilitySecretURL: isCapabilitySecret,
                autoStart: true,
                accountExists: accountChecker()
            )
            appModel.selection = .activeDownloads
            appModel.goHome()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openBrowserForReplacement(urlOverride: URL? = nil) async {
        errorMessage = nil
        let targetURL = urlOverride ?? initialPageURL ?? URL(string: "https://")!
        guard let hostURL = URL(string: targetURL.absoluteString),
              ["http", "https"].contains(hostURL.scheme?.lowercased() ?? "") else {
            errorMessage = L10n.t("Enter a valid http(s) URL first to open in the built-in browser.")
            return
        }
        let sid = UUID()
        do {
            _ = try await downloads.registerBrowserReplacementSession(sessionID: sid, targetJobID: job.id)
            activeBrowserSessionID = sid
            await appModel.browserManager.open(url: hostURL, sourcePage: initialPageURL ?? hostURL)
            showingBrowser = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func evaluateBrowserCapture(
        sessionID: UUID?,
        candidateURL: URL,
        suggestedName: String,
        sourcePage: URL?
    ) async {
        candidateLinkText = candidateURL.absoluteString
        browserSuggestedName = suggestedName
        browserSourcePageURL = sourcePage?.absoluteString
        isCapabilitySecret = true

        guard let sessionID else {
            await runVerification(allowFullPrefixRead: false)
            return
        }

        isVerifying = true
        errorMessage = nil
        defer { isVerifying = false }

        do {
            let decision = try await downloads.evaluateBrowserReplacementDownload(
                sessionID: sessionID,
                suggestedFilename: suggestedName,
                candidateURLString: candidateURL.absoluteString,
                sourcePageURL: sourcePage?.absoluteString,
                allowFullPrefixRead: false,
                accountExists: accountChecker()
            )
            ambiguousFilenameWarning = decision.isAmbiguousFilename
            verifiedSession = decision.session
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
