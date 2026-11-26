import SwiftUI

struct AddStorageView: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var showingYandexForm = false
    @State private var cloudProfileToConnect: CloudProviderProfile?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("Add Storage"))
                        .font(.title2.weight(.semibold))
                    Text(L10n.t("Choose a provider. The connection will appear in the Storages section."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                httpLinksNote

                cloudProviderCards

                if !appModel.isRcloneAvailable {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("rclone not found"))
                                .font(.callout.weight(.medium))
                            Text(L10n.t("Bundled rclone is required to connect storages. Check Components in Settings and try again."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(L10n.t("Open Settings")) {
                            appModel.navigate(to: .settings)
                        }
                    }
                    .cardStyle()
                }
            }
            .frame(maxWidth: 780, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(L10n.t("Add Storage"))
        .sheet(isPresented: $showingYandexForm) {
            AddAccountView { account in
                Task {
                    await appModel.handleAccountAdded(account)
                }
            }
            .environmentObject(appModel.accountManager)
        }
        .sheet(item: $cloudProfileToConnect) { profile in
            AddCloudAccountView(profile: profile) { account in
                Task {
                    await appModel.handleAccountAdded(account)
                }
            }
            .environmentObject(appModel)
            .environmentObject(appModel.accountManager)
        }
    }

    private var httpLinksNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "globe")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("Direct HTTP/HTTPS links"))
                    .font(.callout.weight(.medium))
                Text(L10n.t("Open them in Download by Link — no separate connection is required."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardStyle()
    }

    /// Cloud storage providers use the same connection-card layout.
    private var cloudProviderCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("Storages"))
                .font(.headline)

            VStack(spacing: 10) {
                ForEach(CloudProviderProfile.all) { profile in
                    cloudCard(profile)
                }

                if let yandex = appModel.registry.provider(for: .yandexDisk) {
                    yandexRow(yandex)
                }
            }

            Text(L10n.t("Public Google Drive, Dropbox, and OneDrive links work in Download by Link without connecting an account."))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private func yandexRow(_ provider: StorageProvider) -> some View {
        providerRow(
            icon: provider.systemImage,
            title: provider.displayName,
            requirementBadge: L10n.t("OAuth token required"),
            summary: L10n.t("Yandex Disk account via rclone. Browse My Disk, download files and folders, view history and queue."),
            buttonHelp: appModel.isRcloneAvailable
                ? L10n.t("Add account using an OAuth token")
                : L10n.t("Check Components in Settings first")
        ) {
            showingYandexForm = true
        }
    }

    private func cloudCard(_ profile: CloudProviderProfile) -> some View {
        providerRow(
            icon: cloudIcon(profile.providerID),
            title: profile.displayName,
            requirementBadge: profile.requiresClientCredentials ? L10n.t("own Client ID required") : nil,
            summary: profile.summary,
            buttonHelp: appModel.isRcloneAvailable
                ? L10n.t("Authorize in your default browser")
                : L10n.t("Check Components in Settings first")
        ) {
            cloudProfileToConnect = profile
        }
    }

    private func providerRow(
        icon: String,
        title: String,
        requirementBadge: String?,
        summary: String,
        buttonHelp: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.title3.weight(.semibold))
                        Text(L10n.t("Available"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.12)))
                        if let requirementBadge {
                            Text(requirementBadge)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button(action: action) {
                    Text(L10n.t("Connect"))
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appModel.isRcloneAvailable)
                .help(buttonHelp)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.f("Connect %@", title))
    }

    private func cloudIcon(_ providerID: ProviderID) -> String {
        switch providerID {
        case .googleDrive: return "cloud"
        case .dropbox: return "shippingbox"
        case .oneDrive: return "cloud.sun"
        default: return "cloud.fill"
        }
    }
}
