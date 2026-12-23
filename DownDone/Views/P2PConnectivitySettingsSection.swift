import SwiftUI

/// Настройки прямого P2P-подключения (строго STUN-only, без ретрансляторов/TURN).
struct P2PConnectivitySettingsSection: View {
    var isCompact: Bool = false

    @State private var settings = P2PConnectivitySettings.load()
    @State private var isTesting = false
    @State private var report: P2PConnectivityDiagnosticReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label(L10n.t("Direct P2P Connection"), systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)

                if settings.enabledCount > 0 {
                    Text("\(settings.enabledCount) / \(P2PConnectivitySettings.totalMethodCount)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }

                Spacer(minLength: 8)

                Toggle(
                    L10n.t("Enable all"),
                    isOn: Binding(
                        get: { settings.allEnabled },
                        set: { enabled in
                            settings.setAll(enabled)
                            settings.save()
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Text(L10n.t("Extra direct connection methods to improve PC-to-PC transfers without routing files through any server (STUN-only, no TURN relays)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                methodToggle(
                    title: L10n.t("Direct connection over TCP (ICE-TCP)"),
                    description: L10n.t("Allows WebRTC to try direct TCP connections when UDP is blocked or throttled."),
                    isOn: binding(\.enableIceTcp)
                )
                methodToggle(
                    title: L10n.t("Backup STUN servers (alternative ports)"),
                    description: L10n.t("Adds public STUN-only servers on alternative ports if the primary STUN server is unreachable."),
                    isOn: binding(\.enableExtraStunServers)
                )
                methodToggle(
                    title: L10n.t("Temporary router port mapping (UPnP / NAT-PMP)"),
                    description: L10n.t("Requests a temporary port mapping on your local router during transfers and releases it afterward."),
                    isOn: binding(\.enablePortMapping)
                )
                methodToggle(
                    title: L10n.t("Single-port UDP multiplexing (ICE UDP Mux)"),
                    description: L10n.t("Reuses a single UDP port for WebRTC connections, which can help with strict firewalls."),
                    isOn: binding(\.enableIceUdpMux)
                )
                methodToggle(
                    title: L10n.t("IPv6 direct connections (DHT6)"),
                    description: L10n.t("Enables IPv6 peer discovery for .torrent transfers to bypass IPv4 NAT when IPv6 is available."),
                    isOn: binding(\.enableIpv6)
                )
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    runDiagnostic()
                } label: {
                    if isTesting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.t("Testing…"))
                        }
                    } else {
                        Text(L10n.t("Test connectivity"))
                    }
                }
                .controlSize(.small)
                .disabled(isTesting)

                Spacer(minLength: 8)

                Text(L10n.t("Changes apply to new P2P and .torrent transfers."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let report {
                diagnosticResultsView(report)
            }
        }
        .cardStyle()
        .onAppear {
            settings = P2PConnectivitySettings.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            settings = P2PConnectivitySettings.load()
        }
    }

    private func binding(_ keyPath: WritableKeyPath<P2PConnectivitySettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { value in
                settings[keyPath: keyPath] = value
                settings.save()
            }
        )
    }

    private func methodToggle(title: String, description: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                Text(description)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func runDiagnostic() {
        isTesting = true
        let snapshot = settings
        Task {
            let result = await P2PConnectivityProbe.runDiagnostic(settings: snapshot)
            report = result
            isTesting = false
        }
    }

    private func diagnosticResultsView(_ report: P2PConnectivityDiagnosticReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            diagnosticRow(
                ok: report.primaryStunOK,
                label: report.primaryStunOK
                    ? L10n.f("Primary STUN reachable (%@)", report.primaryStunMapped ?? "")
                    : L10n.t("Primary STUN unreachable (UDP may be blocked)")
            )
            if report.backupStunChecked {
                diagnosticRow(
                    ok: report.backupStunOK,
                    label: report.backupStunOK
                        ? L10n.f("Backup STUN reachable (%@)", report.backupStunMapped ?? "")
                        : L10n.t("Backup STUN unreachable")
                )
            }
            if report.routerChecked {
                diagnosticRow(
                    ok: report.routerKind != nil,
                    label: report.routerKind.map {
                        L10n.f("Router port mapping available (%@)", $0.rawValue)
                    } ?? L10n.t("Router port mapping (UPnP / NAT-PMP) not detected")
                )
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private func diagnosticRow(ok: Bool, label: String) -> some View {
        Label(label, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(ok ? Color.green : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Контекстная подсказка при проблемах с прямым P2P/BitTorrent-соединением.
struct P2PConnectivitySuggestionBanner: View {
    enum Mode {
        case p2p
        case torrent
    }

    let mode: Mode
    let onOpenSettings: () -> Void

    @AppStorage(P2PConnectivitySettings.enableIceTcpKey) private var enableIceTcp = false
    @AppStorage(P2PConnectivitySettings.enableExtraStunServersKey) private var enableExtraStunServers = false
    @AppStorage(P2PConnectivitySettings.enablePortMappingKey) private var enablePortMapping = false
    @AppStorage(P2PConnectivitySettings.enableIceUdpMuxKey) private var enableIceUdpMux = false
    @AppStorage(P2PConnectivitySettings.enableIpv6Key) private var enableIpv6 = false

    @State private var justEnabled = false

    private var needsHelp: Bool {
        switch mode {
        case .p2p:
            return !(enableIceTcp && enableExtraStunServers && enablePortMapping && enableIceUdpMux && enableIpv6)
        case .torrent:
            return !(enablePortMapping && enableIpv6)
        }
    }

    var body: some View {
        if justEnabled {
            Label(
                mode == .p2p
                    ? L10n.t("Direct P2P methods enabled — try connecting again.")
                    : L10n.t("Port mapping and IPv6 enabled — applies to new transfers."),
                systemImage: "checkmark.circle.fill"
            )
            .font(.caption)
            .foregroundStyle(.green)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.green.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.green.opacity(0.25))
            )
        } else if needsHelp {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    mode == .p2p
                        ? L10n.t("Connection trouble? Try enabling extra direct P2P methods (STUN-only, no server relay).")
                        : L10n.t("Peers not connecting? Enabling router port mapping (UPnP/NAT-PMP) and IPv6 can help direct connections.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button {
                        enableRecommended()
                    } label: {
                        Text(
                            mode == .p2p
                                ? L10n.t("Enable all methods")
                                : L10n.t("Enable port mapping & IPv6")
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(L10n.t("P2P Settings")) {
                        onOpenSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.22))
            )
        }
    }

    private func enableRecommended() {
        var current = P2PConnectivitySettings.load()
        switch mode {
        case .p2p:
            current.setAll(true)
        case .torrent:
            current.enablePortMapping = true
            current.enableIpv6 = true
        }
        current.save()
        justEnabled = true
    }
}
