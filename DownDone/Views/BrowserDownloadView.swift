import AppKit
import SwiftUI
import WebKit

struct BrowserDownloadView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject var manager: BrowserSessionManager
    var preferredDestinationDirectory: URL? = nil
    let onDismiss: () -> Void
    var onDownloadStarted: (() -> Void)? = nil
    var onReplacementCaptured: ((URL, String, URL?) -> Void)? = nil

    @StateObject private var viewModel = BrowserDownloadViewModel()
    @State private var showingCloseConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            ZStack(alignment: .bottom) {
                webContent
                if manager.isPreparing {
                    preparationOverlay
                }
                if let proposal = manager.proposal {
                    confirmationCard(proposal)
                        .padding(20)
                }
            }

            if let error = manager.errorMessage ?? viewModel.localError {
                errorBanner(error)
            }
        }
        .frame(minWidth: 900, minHeight: 620)
        .onDisappear {
            manager.browserViewDidDisappear()
        }
        .alert(L10n.t("Download detected"), isPresented: $showingCloseConfirmation) {
            Button(L10n.t("Keep Open"), role: .cancel) {}
            Button(L10n.t("Cancel"), role: .destructive) {
                manager.cancelPendingDownload()
                manager.closeBrowser()
                onDismiss()
            }
        } message: {
            Text(L10n.t("Close the built-in browser and cancel the detected download?"))
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                manager.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(!manager.canGoBack)
            .help(L10n.t("Back"))
            .accessibilityLabel(L10n.t("Back"))

            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(manager.addressText.isEmpty ? L10n.t("Isolated session") : manager.addressText)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityLabel(L10n.t("Page address"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: 620, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )

            if manager.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .help(L10n.t("Loading page"))
            }

            Spacer(minLength: 8)

            Text(L10n.t("Isolated browser"))
                .font(.caption2)
                .foregroundStyle(.tertiary)

            Button(L10n.t("Close")) {
                if manager.proposal != nil {
                    showingCloseConfirmation = true
                } else {
                    manager.closeBrowser()
                    onDismiss()
                }
            }
            .keyboardShortcut(.cancelAction)
            .help(L10n.t("Close browser and destroy session"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var webContent: some View {
        if let webView = manager.webView {
            BrowserWebView(webView: webView)
                .id(manager.sessionID)
        } else {
            ContentUnavailableView {
                Label(L10n.t("Browser session closed"), systemImage: "safari")
            } description: {
                Text(L10n.t("Reopen the page from Download by Link."))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var preparationOverlay: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(L10n.t("Analyzing download…"))
                .font(.callout)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule())
        .padding(24)
    }

    private func confirmationCard(_ proposal: BrowserDownloadProposal) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text(L10n.t("Download detected"))
                    .font(.headline)
                Spacer()
                Text(proposal.engineDescription)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text(L10n.t("Name")).foregroundStyle(.secondary)
                    Text(proposal.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                GridRow {
                    Text(L10n.t("Size")).foregroundStyle(.secondary)
                    Text(proposal.size.map { FileSizeFormatter.string(for: $0) } ?? L10n.t("unknown"))
                }
                GridRow {
                    Text(L10n.t("Domain")).foregroundStyle(.secondary)
                    Text(proposal.domain.isEmpty ? "—" : proposal.domain)
                }
                GridRow {
                    Text(L10n.t("Format")).foregroundStyle(.secondary)
                    Text(proposal.formatDescription)
                }
                GridRow {
                    Text(L10n.t("Method")).foregroundStyle(.secondary)
                    Text(proposal.recommendedEngine == .aria2
                         ? L10n.t("aria2 without cookies")
                         : L10n.t("WebKit with current session"))
                }
            }
            .font(.callout)

            if proposal.recommendedEngine == .webkit {
                Text(L10n.t("This file depends on the browser session. Cookies are not passed to aria2; WebKit will complete the download."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.t("The link was verified without cookies. After confirmation, the browser will close and the download will join the main queue."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.t("Cancel")) {
                    viewModel.cancel(manager: manager)
                }
                if let onReplacementCaptured {
                    Button {
                        if let captured = manager.consumeProposalForLinkReplacement() {
                            onDismiss()
                            onReplacementCaptured(captured.candidateURL, captured.suggestedName, captured.sourcePage)
                        } else {
                            viewModel.localError = L10n.t("This browser download did not provide a direct URL compatible with link replacement verification.")
                        }
                    } label: {
                        Label(L10n.t("Use for Link Replacement"), systemImage: "link.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if let preferredDestinationDirectory {
                    Button(L10n.t("Choose Folder…")) {
                        viewModel.confirm(
                            manager: manager,
                            downloads: downloads,
                            preferredDirectory: preferredDestinationDirectory
                        ) { started in
                            if started {
                                onDismiss()
                                onDownloadStarted?()
                            }
                        }
                    }
                    Button {
                        viewModel.confirmToDirectory(
                            preferredDestinationDirectory,
                            manager: manager,
                            downloads: downloads
                        ) { started in
                            if started {
                                onDismiss()
                                onDownloadStarted?()
                            }
                        }
                    } label: {
                        Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button {
                        viewModel.confirm(
                            manager: manager,
                            downloads: downloads,
                            preferredDirectory: nil
                        ) { started in
                            if started {
                                onDismiss()
                                onDownloadStarted?()
                            }
                        }
                    } label: {
                        Label(L10n.t("Download"), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 640)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14))
        )
        .shadow(radius: 18, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.f("Download detected: %@", proposal.name))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct BrowserWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
