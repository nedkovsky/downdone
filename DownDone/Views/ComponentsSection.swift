import SwiftUI

/// Раздел «Настройки → Компоненты»: встроенные rclone и aria2,
/// их версии, источники и статусы. Значения определяются автоматически
/// через DependencyManager.
struct ComponentsSection: View {
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        ComponentsSectionContent(installer: appModel.componentInstaller)
    }
}

private struct ComponentsSectionContent: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var installer: ComponentInstaller

    @State private var expandedComponents: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L10n.t("Components"), systemImage: "shippingbox")
                    .font(.headline)

                Spacer()

                Button(L10n.t("Download missing")) {
                    Task {
                        await appModel.downloadMissingComponents()
                    }
                }
                .controlSize(.small)
                .disabled(installer.isBusy || appModel.missingDownloadableComponents.isEmpty)

                Button {
                    Task { await appModel.checkAllComponentUpdates(manual: true) }
                } label: {
                    if appModel.isCheckingComponentUpdates {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Label(L10n.t("Check for updates"), systemImage: "arrow.down.circle")
                    }
                }
                .controlSize(.small)
                .disabled(appModel.isCheckingComponentUpdates || appModel.isUpdatingComponents || installer.isBusy)

                Button {
                    Task { await appModel.revalidateComponents() }
                } label: {
                    Label(L10n.t("Check all"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(appModel.isDiscoveringComponents)
            }

            Text(L10n.t("Components can be bundled, downloaded, or installed separately. A missing component does not disable other downloads."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !appModel.availableComponentUpdates.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(L10n.f("Component updates available: %lld", appModel.availableComponentUpdates.count))
                        .font(.callout.weight(.medium))
                    Spacer(minLength: 6)
                    Button {
                        Task { await appModel.installAllComponentUpdates() }
                    } label: {
                        if appModel.isUpdatingComponents {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Text(L10n.t("Update all"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appModel.isUpdatingComponents || installer.isBusy)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let message = appModel.componentUpdatesMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(appModel.availableComponentUpdates.isEmpty ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            headerRow

            if appModel.isDiscoveringComponents && appModel.components.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("Checking components…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(appModel.components, id: \.id.rawValue) { status in
                    componentRow(status)
                }
            }
        }
        .cardStyle()
    }

    // MARK: - Table

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(L10n.t("Component"))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.t("Version"))
                .frame(width: 90, alignment: .leading)
            Text(L10n.t("Source"))
                .frame(width: 120, alignment: .leading)
            Text(L10n.t("Status"))
                .frame(width: 120, alignment: .leading)
            Color.clear
                .frame(width: 18)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private func componentRow(_ status: ComponentStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                toggleExpanded(status.id.rawValue)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded(status.id.rawValue) ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)

                    Text(status.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(status.version ?? "—")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .leading)

                    sourceBadge(status.source)
                        .frame(width: 120, alignment: .leading)

                    stateBadge(status)
                        .frame(width: 120, alignment: .leading)

                    if appModel.isDiscoveringComponent(status.id) {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Color.clear
                            .frame(width: 18)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let progress = installer.progress[status.id] {
                VStack(alignment: .leading, spacing: 4) {
                    if progress.running {
                        ProgressView(value: progress.fraction)
                            .progressViewStyle(.linear)
                    }
                    Text(progress.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.leading, 20)
            }
            if let offer = appModel.availableComponentUpdates[status.id] {
                HStack(spacing: 8) {
                    Text(L10n.f("Update available: %@", offer.availableVersion))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    Spacer(minLength: 4)
                    Button {
                        Task { await appModel.installComponentUpdate(status.id) }
                    } label: {
                        if installer.progress[status.id]?.running == true {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Text(L10n.t("Update"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appModel.isUpdatingComponents || installer.isBusy)
                }
                .padding(.leading, 20)
            }
            if !status.isAvailable && status.id == .aria2 {
                HStack(spacing: 8) {
                    Text(L10n.t("Install with Homebrew (brew install aria2) or choose a trusted executable."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(L10n.t("Choose file…")) {
                        appModel.chooseComponentExecutable(.aria2)
                    }
                    .controlSize(.small)
                }
                .padding(.leading, 20)
            } else if !status.isAvailable || status.source == .downloaded {
                HStack {
                    if !status.isAvailable && ComponentInstaller.isDownloadable(status.id) {
                        Button(L10n.t("Download")) {
                            Task {
                                await installer.install(status.id)
                                await appModel.revalidateComponent(status.id)
                                if status.id == .rclone && appModel.isRcloneAvailable {
                                    await appModel.refreshRemotes()
                                }
                            }
                        }.disabled(installer.progress[status.id]?.running == true || installer.isInstallingMissing)
                    }
                    if status.source == .downloaded {
                        Button(L10n.t("Remove")) {
                            Task {
                                do { try installer.removeDownloaded(status.id) } catch { return }
                                await appModel.revalidateComponent(status.id)
                            }
                        }.disabled(installer.progress[status.id]?.running == true || installer.isInstallingMissing)
                    }
                }
                .controlSize(.small)
                .padding(.leading, 20)
            }

            if isExpanded(status.id.rawValue) {
                detail(for: status)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }

    private func detail(for status: ComponentStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let path = status.path {
                labeledRow(L10n.t("Path"), path)
            }
            if let architecture = status.architecture {
                labeledRow(L10n.t("Architecture"), architecture)
            }
            if let version = status.version {
                labeledRow(L10n.t("Version"), version)
            }
            if case .bundled = status.source {
                labeledRow(
                    L10n.t("Integrity"),
                    status.integrityVerified
                        ? L10n.t("Verified (SHA-256 matched; signed with the app)")
                        : L10n.t("Not verified")
                )
            }
            if status.source == .downloaded {
                labeledRow(
                    L10n.t("Integrity"),
                    L10n.t("Verified (SHA-256 matched)")
                )
            }
            if status.source == .verifiedUpdate {
                labeledRow(L10n.t("Integrity"), L10n.t("Publisher signature and SHA-256 verified"))
            }
            if let message = status.message, !message.isEmpty {
                let level = status.isAvailable ? Color.secondary : Color.red
                Text(message)
                    .font(.caption)
                    .foregroundStyle(level)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !status.isAvailable {
                Text(appModel.componentHint(for: status.id))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            BentoFlowLayout(spacing: 10) {
                Button(L10n.t("Check again")) {
                    Task { await appModel.revalidateComponent(status.id) }
                }
                .disabled(appModel.isDiscoveringComponent(status.id)
                          || (status.id == .ytDlp && appModel.isCheckingYTDLPUpdate))

                Button(L10n.t("Choose file…")) {
                    appModel.chooseComponentExecutable(status.id)
                }
                .disabled(status.id == .ytDlp && appModel.isCheckingYTDLPUpdate)

                if appModel.hasUserPath(for: status.id) {
                    Button(L10n.t("Reset to bundled")) {
                        Task { await appModel.resetComponent(status.id) }
                    }
                    .disabled(status.id == .ytDlp && appModel.isCheckingYTDLPUpdate)
                }

                if status.id == .ytDlp {
                    Button(L10n.t("Check for update")) {
                        Task { await appModel.checkYTDLPUpdate() }
                    }
                    .disabled(appModel.isCheckingYTDLPUpdate)

                    if appModel.availableYTDLPVersion != nil && !appModel.hasUserPath(for: .ytDlp) {
                        Button(L10n.t("Install update")) {
                            Task { await appModel.installYTDLPUpdate() }
                        }
                        .disabled(appModel.isCheckingYTDLPUpdate)
                    }
                    if status.source == .verifiedUpdate {
                        Button(L10n.t("Reset to bundled")) {
                            Task { await appModel.useBundledYTDLP() }
                        }
                        .disabled(appModel.isCheckingYTDLPUpdate)
                    }
                }
            }
            .controlSize(.small)

            if status.id == .ytDlp, let update = appModel.ytdlpUpdateStatus {
                Text(update)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 4)
    }

    private func labeledRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 98, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Badges

    @ViewBuilder
    private func sourceBadge(_ source: DependencyComponentSource?) -> some View {
        if let source {
            HStack(spacing: 4) {
                Image(systemName: sourceIcon(for: source))
                    .font(.caption2)
                Text(source.title)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            Text("—")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func sourceIcon(for source: DependencyComponentSource) -> String {
        switch source {
        case .bundled: "shippingbox.fill"
        case .downloaded: "arrow.down.circle.fill"
        case .verifiedUpdate: "checkmark.seal.fill"
        case .user: "person.fill"
        case .system: "desktopcomputer"
        }
    }

    private func stateBadge(_ status: ComponentStatus) -> some View {
        switch status.state {
        case .ready:
            return StatusBadge(color: .green, text: L10n.t("Ready"))
        case .warning:
            return StatusBadge(color: .orange, text: L10n.t("Warning"))
        case .failed:
            return StatusBadge(color: .red, text: status.isAvailable ? L10n.t("Checking") : L10n.t("Not found"))
        }
    }

    private func isExpanded(_ rawValue: String) -> Bool {
        expandedComponents.contains(rawValue)
    }

    private func toggleExpanded(_ rawValue: String) {
        if isExpanded(rawValue) {
            expandedComponents.remove(rawValue)
        } else {
            expandedComponents.insert(rawValue)
        }
    }
}
