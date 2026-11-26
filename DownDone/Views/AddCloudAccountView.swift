import SwiftUI

/// Подключение облачного провайдера (Google Drive, Dropbox, OneDrive).
/// Google Drive требует собственные Client ID/Secret (встроенный клиент
/// rclone для Drive выводится из эксплуатации в 2026 году).
struct AddCloudAccountView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var accountManager: AccountManager
    @Environment(\.dismiss) private var dismiss

    let profile: CloudProviderProfile
    let existingAccount: Account?
    let onSaved: (Account) -> Void

    @StateObject private var viewModel: AddCloudAccountViewModel
    @State private var showingGoogleHelp = false

    init(
        profile: CloudProviderProfile,
        existingAccount: Account? = nil,
        onSaved: @escaping (Account) -> Void
    ) {
        self.profile = profile
        self.existingAccount = existingAccount
        self.onSaved = onSaved
        _viewModel = StateObject(
            wrappedValue: AddCloudAccountViewModel(profile: profile, existingAccount: existingAccount)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            Group {
                switch viewModel.stage {
                case .input, .failure:
                    configurationForm
                case .authorizing:
                    authorizingView
                case .validating:
                    validatingView
                case .readyToSave:
                    if viewModel.isReconnect {
                        reconnectConfirmView
                    } else {
                        namingForm
                    }
                case .saved:
                    savedView
                }
            }

            if let message = viewModel.errorMessage, !message.isEmpty {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 0)

            footer
        }
        .padding(22)
        .frame(width: 560, height: profile.requiresClientCredentials ? 500 : 460)
        .sheet(isPresented: $showingGoogleHelp) {
            GoogleDriveOAuthHelpSheet(rcloneGuideURL: profile.helpURL)
        }
        .task {
            await viewModel.loadExistingCredentialsIfNeeded(using: accountManager)
            if viewModel.stage == .validating {
                await runValidationAndOfferSave()
            }
        }
        .onChange(of: viewModel.stage) { _, newStage in
            if newStage == .validating {
                Task { await runValidationAndOfferSave() }
            }
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: providerImage)
                .font(.system(size: 26))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.f("Connect to %@", profile.displayName))
                    .font(.title2.weight(.semibold))
                Text(profile.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.t("Close"))
        }
    }

    private var configurationForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            if profile.requiresClientCredentials {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Client ID of your own Google OAuth client"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("1234567890-abc.apps.googleusercontent.com", text: $viewModel.clientID)
                        .textFieldStyle(.roundedBorder)

                    Text("Client Secret")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if viewModel.isClientSecretVisible {
                            TextField("GOCSPX-…", text: $viewModel.clientSecret)
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("GOCSPX-…", text: $viewModel.clientSecret)
                                .textFieldStyle(.roundedBorder)
                        }
                        Button {
                            viewModel.isClientSecretVisible.toggle()
                        } label: {
                            Image(systemName: viewModel.isClientSecretVisible ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(L10n.t("Show or hide secret"))
                    }

                    Text(profile.clientCredentialsHint ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if viewModel.isReconnect {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text(L10n.t("If Google Drive disconnects every 7 days, switch your OAuth app from “Testing” to “In production” (Publish App) in Google Cloud Console — no Google verification is needed for personal use."))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    HStack(spacing: 12) {
                        Button(L10n.t("How to get Client ID & Secret?")) {
                            showingGoogleHelp = true
                        }
                        .controlSize(.small)

                        Button(L10n.t("rclone guide for creating a Client ID")) {
                            if let url = profile.helpURL {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.link)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
            }

            if profile.offersDriveTypeChoice {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Drive type"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $viewModel.oneDriveType) {
                        Text(L10n.t("Personal (OneDrive Personal)")).tag("personal")
                        Text(L10n.t("Work (OneDrive Business)")).tag("business")
                    }
                    .pickerStyle(.radioGroup)
                    Text(L10n.t("Work drives in organizations with multiple drives may require selecting a specific drive; if the connection cannot find a drive, a clear error will be shown."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(L10n.t("Your browser will open: grant access on the provider's page and return to DownDone. The token is stored only in macOS Keychain and is not shown after connecting."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var authorizingView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.f("Authorizing %@…", profile.displayName))
                    .font(.callout.weight(.medium))
            }
            if let status = viewModel.statusText {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var validatingView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.f("Verifying connection: reading %@ root…", profile.displayName))
                    .font(.callout.weight(.medium))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var reconnectConfirmView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.t("Authorization complete, connection verified."), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout.weight(.medium))
            Text(L10n.f("Credentials for \"%@\" will be replaced; download history and name will be kept.", viewModel.displayName))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var namingForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.t("Authorization complete. Connection verified successfully."), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout.weight(.medium))

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("Connection name"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("e.g., Personal"), text: $viewModel.displayName)
                    .textFieldStyle(.roundedBorder)
                Text(L10n.t("The connection will appear as a separate item in the Storages section."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var savedView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.t("Connection added"), systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .font(.callout.weight(.medium))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch viewModel.stage {
            case .authorizing:
                Button(L10n.t("Cancel authorization")) {
                    viewModel.cancelAuthorization()
                }
            case .input, .failure:
                if !appModel.isRcloneAvailable {
                    Label(L10n.t("Bundled rclone is unavailable: check Components in Settings"), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    startAuthorization()
                } label: {
                    Label(L10n.t("Connect via browser"), systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canAuthorize || !appModel.isRcloneAvailable)
                .help(L10n.t("Opens your default browser"))
            case .readyToSave:
                Spacer()
                Button(L10n.t("Save connection")) {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    viewModel.isReconnect == false
                        && viewModel.displayName.trimmingCharacters(in: .whitespaces).isEmpty
                        || viewModel.isSaving
                )
            case .saved:
                Spacer()
                Button(L10n.t("Done")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            case .validating:
                Spacer()
            }
        }
    }

    // MARK: - Actions

    private func startAuthorization() {
        guard let executableURL = appModel.dependencyManager.resolvedURL(for: .rclone) else {
            viewModel.errorMessage = L10n.t("Bundled rclone is unavailable. Check Components in Settings.")
            return
        }
        viewModel.authorizeUsingSystemBrowser(executableURL: executableURL)
    }

    private func runValidationAndOfferSave() async {
        if await viewModel.validateIfNeeded(using: accountManager) {
            if !viewModel.isReconnect,
               viewModel.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                viewModel.displayName = profile.displayName
            }
        }
    }

    private func save() async {
        if let account = await viewModel.saveUsing(accountManager: accountManager) {
            onSaved(account)
        }
    }

    private var providerImage: String {
        switch profile.providerID {
        case .googleDrive: return "cloud"
        case .dropbox: return "shippingbox"
        case .oneDrive: return "cloud.sun"
        default: return "cloud.fill"
        }
    }
}

private struct GoogleDriveOAuthHelpSheet: View {
    @Environment(\.dismiss) private var dismiss
    let rcloneGuideURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("How to Connect Google Drive"))
                    .font(.title2.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Close"))
            }
            .padding(24)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("Why Your Own Client ID Is Required"))
                            .font(.headline)
                        Text(L10n.t("Google restricts shared OAuth clients for Google Drive, and rclone's built-in Client ID is being retired in 2026. Creating a personal Desktop OAuth client in Google Cloud Console is free and takes about 2 minutes."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.t("Step-by-Step Setup in Google Cloud Console"))
                            .font(.headline)

                        numberedStep(1, L10n.t("Open Google Cloud Console and create a new project (or select an existing one)."))
                        numberedStep(2, L10n.t("Go to APIs & Services → Library, search for “Google Drive API”, and click Enable."))
                        numberedStep(3, L10n.t("Open Google Auth Platform → Branding / Audience (or OAuth consent screen), choose External, enter an app name and email, and save."))
                        numberedStep(4, L10n.t("Open Google Auth Platform → Clients (or APIs & Services → Credentials → Create Credentials → OAuth client ID), select Desktop app, and create it."))
                        numberedStep(5, L10n.t("Copy the Client ID and Client Secret and paste them into DownDone."))

                        HStack(spacing: 14) {
                            if let consoleURL = URL(string: "https://console.cloud.google.com/") {
                                Link(L10n.t("Open Google Cloud Console"), destination: consoleURL)
                                    .font(.callout)
                            }
                            if let rcloneGuideURL {
                                Link(L10n.t("rclone guide for creating a Client ID"), destination: rcloneGuideURL)
                                    .font(.callout)
                            }
                        }
                        .padding(.top, 4)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.t("Important: Avoid the 7-Day Token Expiry"), systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.orange)

                        Text(L10n.t("If you leave your app in “Testing” mode, Google expires the refresh token every 7 days and you will have to reconnect every week."))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(L10n.t("To make the connection long-lived, open Google Auth Platform → Audience (or OAuth consent screen) and click “Publish App” to switch to “In production”. You do not need to submit the app for Google verification for personal use."))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(L10n.t("On your first sign-in, Google will show “Google hasn't verified this app”. Click Advanced → Go to your app (unsafe) to approve your own personal client."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.orange.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                    )
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 660, height: 560)
    }

    private func numberedStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number).")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .trailing)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
