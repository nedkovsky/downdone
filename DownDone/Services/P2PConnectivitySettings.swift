import Foundation

/// Настройки прямого P2P-подключения (строго без ретрансляторов/TURN: 0 байт файлов через сервер).
/// Все методы по умолчанию выключены, чтобы не менять текущее поведение и приватность без согласия пользователя.
struct P2PConnectivitySettings: Equatable, Sendable {
    static let enableIceTcpKey = "p2pEnableIceTcp"
    static let enableExtraStunServersKey = "p2pEnableExtraStunServers"
    static let enablePortMappingKey = "p2pEnablePortMapping"
    static let enableIceUdpMuxKey = "p2pEnableIceUdpMux"
    static let enableIpv6Key = "p2pEnableIpv6"

    static let totalMethodCount = 5

    static let backupStunServers: [String] = [
        "stun:stun.cloudflare.com:3478",
        "stun:stun.l.google.com:19302",
        "stun:stun1.l.google.com:19302"
    ]

    var enableIceTcp: Bool
    var enableExtraStunServers: Bool
    var enablePortMapping: Bool
    var enableIceUdpMux: Bool
    var enableIpv6: Bool

    init(
        enableIceTcp: Bool = false,
        enableExtraStunServers: Bool = false,
        enablePortMapping: Bool = false,
        enableIceUdpMux: Bool = false,
        enableIpv6: Bool = false
    ) {
        self.enableIceTcp = enableIceTcp
        self.enableExtraStunServers = enableExtraStunServers
        self.enablePortMapping = enablePortMapping
        self.enableIceUdpMux = enableIceUdpMux
        self.enableIpv6 = enableIpv6
    }

    var allEnabled: Bool {
        enableIceTcp
            && enableExtraStunServers
            && enablePortMapping
            && enableIceUdpMux
            && enableIpv6
    }

    var torrentMethodsEnabled: Bool {
        enablePortMapping && enableIpv6
    }

    var enabledCount: Int {
        [
            enableIceTcp,
            enableExtraStunServers,
            enablePortMapping,
            enableIceUdpMux,
            enableIpv6
        ].filter { $0 }.count
    }

    mutating func setAll(_ enabled: Bool) {
        enableIceTcp = enabled
        enableExtraStunServers = enabled
        enablePortMapping = enabled
        enableIceUdpMux = enabled
        enableIpv6 = enabled
    }

    static func load(defaults: UserDefaults = .standard) -> P2PConnectivitySettings {
        P2PConnectivitySettings(
            enableIceTcp: defaults.bool(forKey: enableIceTcpKey),
            enableExtraStunServers: defaults.bool(forKey: enableExtraStunServersKey),
            enablePortMapping: defaults.bool(forKey: enablePortMappingKey),
            enableIceUdpMux: defaults.bool(forKey: enableIceUdpMuxKey),
            enableIpv6: defaults.bool(forKey: enableIpv6Key)
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(enableIceTcp, forKey: Self.enableIceTcpKey)
        defaults.set(enableExtraStunServers, forKey: Self.enableExtraStunServersKey)
        defaults.set(enablePortMapping, forKey: Self.enablePortMappingKey)
        defaults.set(enableIceUdpMux, forKey: Self.enableIceUdpMuxKey)
        defaults.set(enableIpv6, forKey: Self.enableIpv6Key)
    }

    /// Возвращает строго STUN-only список ICE-серверов, дополняя его резервными при включённой опции.
    func effectiveIceServers(from signalingServers: [String]) -> [String] {
        var combined = signalingServers
        if enableExtraStunServers {
            combined.append(contentsOf: Self.backupStunServers)
        }
        return P2PIceServerPolicy.filterStunOnly(combined)
    }
}
