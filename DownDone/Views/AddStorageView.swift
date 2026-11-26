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

                if let yandex = appModel.registry.provider(for: .yandexDisk) {
                    yandexCard(yandex)
                }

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

    private func yandexCard(_ provider: StorageProvider) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: provider.systemImage)
                    .font(.system(size: 30))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 48, height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(provider.displayName)
                            .font(.title3.weight(.semibold))
                        Text(L10n.t("Available"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.12)))
                        Text(L10n.t("OAuth token required"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Text(L10n.t("Yandex Disk account via rclone. Browse My Disk, download files and folders, view history and queue."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)
            }

            if !provider.capabilities.summary.isEmpty {
                HStack(spacing: 6) {
                    ForEach(provider.capabilities.summary, id: \.self) { capability in
                        Text(capability)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(Color.primary.opacity(0.06))
                            )
                    }
                }
            }

            HStack {
                Text(L10n.t("Existing rclone connections and app accounts remain available."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 12)

                Button {
                    showingYandexForm = true
                } label: {
                    Label(L10n.t("Connect Yandex Disk"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appModel.isRcloneAvailable)
                .help(appModel.isRcloneAvailable ? L10n.t("Add account using an OAuth token") : L10n.t("Find rclone in Settings first"))
            }
        }
        .cardStyle()
    }

    /// Доступные облачные провайдеры этапа 7A.
    private var cloudProviderCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("Other storages"))
                .font(.headline)

            VStack(spacing: 10) {
                ForEach(CloudProviderProfile.all) { profile in
                    cloudCard(profile)
                }
            }

            Text(L10n.t("Public Google Drive, Dropbox, and OneDrive links work in Download by Link without connecting an account."))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private func cloudCard(_ profile: CloudProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: cloudIcon(profile.providerID))
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(profile.displayName)
                            .font(.title3.weight(.semibold))
                        Text(L10n.t("Available"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.12)))
                        if profile.requiresClientCredentials {
                            Text(L10n.t("own Client ID required"))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(profile.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button {
                    cloudProfileToConnect = profile
                } label: {
                    Text(L10n.t("Connect"))
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appModel.isRcloneAvailable)
                .help(appModel.isRcloneAvailable
                      ? L10n.t("Authorize in your default browser")
                      : L10n.t("Check Components in Settings first"))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.f("Connect %@", profile.displayName))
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
