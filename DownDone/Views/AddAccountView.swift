import SwiftUI

struct AddAccountView: View {
    @EnvironmentObject private var accountManager: AccountManager
    @Environment(\.dismiss) private var dismiss

    let onSaved: (Account) -> Void

    @StateObject private var viewModel = AddAccountViewModel()
    @State private var showingHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                ProviderIcon(providerID: .yandexDisk, size: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("New Connection"))
                        .font(.title2.weight(.semibold))
                    Text(L10n.t("Uses a Yandex Disk OAuth token"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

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

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("Connection Name"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("e.g., Main Disk"), text: $viewModel.displayName)
                    .textFieldStyle(.roundedBorder)
                Text(L10n.t("The rclone remote name will be generated automatically."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("OAuth Token"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if viewModel.isTokenVisible {
                        TextField(L10n.t("Paste OAuth token"), text: $viewModel.token)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        SecureField(L10n.t("Paste OAuth token"), text: $viewModel.token)
                            .textFieldStyle(.roundedBorder)
                    }

                    Button(L10n.t("Where to get a token?")) {
                        showingHelp = true
                    }
                    .controlSize(.regular)
                }

                Toggle(L10n.t("Show token while typing"), isOn: $viewModel.isTokenVisible)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Text(L10n.t("The token will be stored only in macOS Keychain and will not be shown after saving."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            verificationView

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Spacer()

                Button(L10n.t("Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    Task { await viewModel.verify(using: accountManager) }
                } label: {
                    if viewModel.verification.isChecking {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(L10n.t("Verify"))
                    }
                }
                .disabled(!viewModel.canVerify)

                Button(L10n.t("Save")) {
                    if viewModel.requestSave() {
                        Task { await save() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canSave || viewModel.isSaving)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 620)
        .frame(minHeight: 430)
        .onChange(of: viewModel.displayName) { _, _ in
            viewModel.resetVerification()
        }
        .onChange(of: viewModel.token) { _, _ in
            viewModel.resetVerification()
        }
        .sheet(isPresented: $showingHelp) {
            TokenHelpView()
        }
        .alert(L10n.t("Save without verification?"), isPresented: $viewModel.showingUnverifiedConfirmation) {
            Button(L10n.t("Cancel"), role: .cancel) {}
            Button(L10n.t("Save Without Verifying")) {
                Task { await save() }
            }
        } message: {
            Text(L10n.t("The token has not been verified. Save anyway? The connection may not work until the token is updated."))
        }
    }

    @ViewBuilder
    private var verificationView: some View {
        switch viewModel.verification {
        case .idle:
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text(L10n.t("Not verified yet"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.t("Checking access to Yandex Disk…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

        case .success:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(L10n.t("Yandex Disk connection is working"))
                    .font(.callout)
            }

        case .failure(let message):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(L10n.t("Verification failed"))
                        .font(.callout.weight(.medium))
                }
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func save() async {
        if let account = await viewModel.save(using: accountManager) {
            onSaved(account)
            dismiss()
        }
    }
}

struct TokenHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("Where to Get an OAuth Token?"))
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
            }
            .padding(24)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    helpSection(
                        title: L10n.t("Method 1. Via Yandex API Sandbox"),
                        steps: [
                            L10n.t("Open the official Yandex Disk API Sandbox."),
                            L10n.t("Sign in to the desired account."),
                            L10n.t("Generate an OAuth token."),
                            L10n.t("Copy the token."),
                            L10n.t("Return to the app and paste the token into the “OAuth Token” field.")
                        ],
                        linkTitle: "https://yandex.ru/dev/disk/poligon/",
                        link: URL(string: "https://yandex.ru/dev/disk/poligon/")
                    )

                    helpSection(
                        title: L10n.t("Method 2. Via Your Own OAuth App"),
                        steps: [
                            L10n.t("Open Yandex OAuth and create an app."),
                            L10n.t("Grant the app the required Disk API permissions."),
                            L10n.t("Get your Client ID and Client Secret."),
                            L10n.t("Complete OAuth authorization and obtain a token."),
                            L10n.t("Copy the OAuth token specifically and paste it into the app.")
                        ],
                        linkTitle: "https://oauth.yandex.ru/",
                        link: URL(string: "https://oauth.yandex.ru/")
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.t("Key Terms"))
                            .font(.headline)
                        Text(L10n.t("Client ID is the identifier of the OAuth app, not the account."))
                            .font(.callout)
                        Text(L10n.t("Client Secret is the secret key of the OAuth app."))
                            .font(.callout)
                        Text(L10n.t("OAuth token is the access key for a specific Yandex Disk account. That is what you need for manual connection in this app."))
                            .font(.callout)
                    }
                    .foregroundStyle(.secondary)

                    Text(L10n.t("The app does not obtain tokens automatically or access third-party websites on your behalf. Yandex may require OAuth app verification or restrict token issuance according to its policies."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(L10n.t("Treat the token like a password. After saving, the app never displays it and stores it only in macOS Keychain."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(L10n.t("If you only entered an access token, automatic renewal via a refresh token is unavailable. When the token expires, add the connection again."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 660, height: 600)
    }

    @ViewBuilder
    private func helpSection(
        title: String,
        steps: [String],
        linkTitle: String,
        link: URL?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)

            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(index + 1).")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 18, alignment: .trailing)
                    Text(step)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let link {
                Link(linkTitle, destination: link)
                    .font(.callout)
            }
        }
    }
}
