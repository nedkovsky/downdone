import Darwin
import Foundation

/// Результат расширенной DNS-проверки трекера или web seed против SSRF / DNS rebinding.
enum TorrentDNSValidationResult: Sendable, Equatable {
    case allowed
    case blockedPrivateAddress(String)
    case invalidURL
    case resolutionFailed

    var isAllowed: Bool {
        self == .allowed
    }
}

/// Политика сетевых адресов для BitTorrent. Это не полноценная сетевая
/// изоляция: она отсекает очевидно локальные/служебные адреса в трекерах,
/// web seed и magnet-ссылках, а также поддерживает pre-flight DNS-проверку
/// против DNS rebinding. Для HTTP-загрузок продолжает действовать отдельный SSRF-прокси.
struct TorrentNetworkPolicy: Sendable {
    typealias HostResolver = @Sendable (String) async throws -> [String]

    let allowLocalForTesting: Bool

    static var production: TorrentNetworkPolicy {
        TorrentNetworkPolicy(allowLocalForTesting: false)
    }

    static var debugForTesting: TorrentNetworkPolicy {
        TorrentNetworkPolicy(allowLocalForTesting: true)
    }

    /// Политика приложения. В DEBUG-сборке локальный пир можно разрешить
    /// переменной окружения для интеграционных проверок; Release всегда
    /// использует production-политику.
    static var appDefault: TorrentNetworkPolicy {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOWNDONE_ALLOW_LOOPBACK_TORRENT"] == "1" {
            return .debugForTesting
        }
        #endif
        return .production
    }

    /// Проверяет tracker URL. Поддерживаются http, https и udp.
    func validateTracker(_ raw: String) -> Bool {
        guard raw.utf8.count <= 2048,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "udp"].contains(scheme),
              let host = url.host, !host.isEmpty else {
            return false
        }
        if scheme == "udp" {
            guard let port = url.port, (1...65535).contains(port) else { return false }
        }
        return isAllowedHost(host)
    }

    func validateTracker(_ url: URL) -> Bool {
        validateTracker(url.absoluteString)
    }

    /// Стандартный локальный ретрекер провайдеров (`retracker.local`),
    /// который массово присутствует в `announce-list` публичных торрентов
    /// (RuTracker, Kinozal и др.) и не должен блокировать загрузку файла.
    static func isBenignRetrackerURL(_ raw: String) -> Bool {
        guard raw.utf8.count <= 2048,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "udp"].contains(scheme),
              let rawHost = url.host, !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "retracker.local" || host.hasSuffix(".retracker.local")
    }

    /// Web seed — только http/https.
    func validateWebSeed(_ raw: String) -> Bool {
        guard raw.utf8.count <= 4096,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else {
            return false
        }
        return isAllowedHost(host)
    }

    func validateWebSeed(_ url: URL) -> Bool {
        validateWebSeed(url.absoluteString)
    }

    func validateTrackerWithDNS(
        _ url: URL,
        resolver: HostResolver? = nil
    ) async -> TorrentDNSValidationResult {
        guard validateTracker(url) else { return .invalidURL }
        return await validateResolvedHost(of: url, resolver: resolver)
    }

    func validateWebSeedWithDNS(
        _ url: URL,
        resolver: HostResolver? = nil
    ) async -> TorrentDNSValidationResult {
        guard validateWebSeed(url) else { return .invalidURL }
        return await validateResolvedHost(of: url, resolver: resolver)
    }

    private func validateResolvedHost(
        of url: URL,
        resolver: HostResolver?
    ) async -> TorrentDNSValidationResult {
        if allowLocalForTesting {
            return .allowed
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            return .invalidURL
        }
        let host = Self.stripBrackets(rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if Self.isIPAddress(host) {
            return .allowed
        }

        let resolve = resolver ?? Self.resolveAddresses(for:)
        let addresses: [String]
        do {
            addresses = try await resolve(host)
        } catch {
            return .resolutionFailed
        }
        guard !addresses.isEmpty else {
            return .resolutionFailed
        }
        for address in addresses {
            if Self.isForbiddenIPAddress(address) {
                return .blockedPrivateAddress(address)
            }
        }
        return .allowed
    }

    static func resolveAddresses(for host: String) async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            try resolveAddressesSynchronously(for: host)
        }.value
    }

    private static func resolveAddressesSynchronously(for host: String) throws -> [String] {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let result else {
            throw HTTPURLPolicyError.unresolvedHost(host)
        }
        defer { freeaddrinfo(result) }

        var addresses: [String] = []
        var seen = Set<String>()
        var current: UnsafeMutablePointer<addrinfo>? = result
        while let entry = current {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let nameStatus = getnameinfo(
                entry.pointee.ai_addr,
                entry.pointee.ai_addrlen,
                &buffer,
                socklen_t(buffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if nameStatus == 0 {
                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let address = String(decoding: bytes, as: UTF8.self)
                if seen.insert(address).inserted {
                    addresses.append(address)
                }
            }
            current = entry.pointee.ai_next
        }
        return addresses
    }

    func isAllowedHost(_ host: String) -> Bool {
        if allowLocalForTesting { return true }
        return !Self.isLocalOrServiceHost(host)
    }

    static func isLocalOrServiceHost(_ rawHost: String) -> Bool {
        var host = stripBrackets(rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return true }
        if host.contains("%") { return true }

        if isIPAddress(host) {
            return isForbiddenIPAddress(host)
        }

        // Отсекаем нестандартные IPv4-записи (127.1, 0177.0.0.1, 2130706433, 0x7f000001).
        var legacyIPv4 = in_addr()
        if inet_aton(host, &legacyIPv4) == 1 {
            return isForbiddenIPv4(legacyIPv4)
        }

        do {
            try HTTPURLPolicy.validateHostSyntax(host, allowLoopbackForTesting: false)
        } catch {
            return true
        }

        // Дополнительные локальные суффиксы.
        if host == "localdomain" || host.hasSuffix(".localdomain")
            || host == "lan" || host.hasSuffix(".lan")
            || host == "home" || host.hasSuffix(".home") {
            return true
        }
        return false
    }

    static func isIPAddress(_ raw: String) -> Bool {
        let host = stripBrackets(raw)
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, host, &ipv6) == 1
    }

    static func isForbiddenIPAddress(_ raw: String) -> Bool {
        var address = stripBrackets(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if let percentIndex = address.firstIndex(of: "%") {
            address = String(address[..<percentIndex])
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            return isForbiddenIPv4(ipv4) || HTTPURLPolicy.isForbiddenIPAddress(address)
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, address, &ipv6) == 1 {
            return isForbiddenIPv6(ipv6) || HTTPURLPolicy.isForbiddenIPAddress(address)
        }

        return true
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func isForbiddenIPv4(_ address: in_addr) -> Bool {
        let value = UInt32(bigEndian: address.s_addr)
        let a = UInt8((value >> 24) & 0xFF)
        let b = UInt8((value >> 16) & 0xFF)
        let c = UInt8((value >> 8) & 0xFF)
        let d = UInt8(value & 0xFF)
        return isForbiddenIPv4Octets(a, b, c, d)
    }

    private static func isForbiddenIPv4Octets(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = d
        if a == 0 || a == 10 || a == 127 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        if a == 198 && (b == 18 || b == 19) { return true }
        if a == 192 && b == 0 && (c == 0 || c == 2) { return true }
        if a == 198 && b == 51 && c == 100 { return true }
        if a == 203 && b == 0 && c == 113 { return true }
        if a == 192 && b == 88 && c == 99 { return true }
        if a >= 224 { return true }
        return false
    }

    private static func isForbiddenIPv6(_ address: in6_addr) -> Bool {
        var copy = address
        let bytes = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return true }

        // ::, ::1, link-local fe80::/10, unique-local fc00::/7, multicast ff00::/8.
        if bytes.allSatisfy({ $0 == 0 }) { return true }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        if (bytes[0] & 0xFE) == 0xFC { return true }
        if bytes[0] == 0xFF { return true }

        // 100::/64 (discard-only), 2001:db8::/32 (documentation), 64:ff9b:1::/48 (local-use NAT64).
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) { return true }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return true }
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4] == 0x00 && bytes[5] == 0x01 {
            return true
        }

        // IPv4-mapped (::ffff:a.b.c.d), IPv4-translated (::ffff:0:a.b.c.d),
        // IPv4-compatible (::a.b.c.d) и well-known NAT64 (64:ff9b::a.b.c.d).
        let mappedPrefix = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF && bytes[11] == 0xFF
        let translatedPrefix = bytes[0..<8].allSatisfy { $0 == 0 }
            && bytes[8] == 0xFF && bytes[9] == 0xFF
            && bytes[10] == 0x00 && bytes[11] == 0x00
        let compatiblePrefix = bytes[0..<12].allSatisfy { $0 == 0 }
        let nat64Prefix = bytes[0] == 0x00 && bytes[1] == 0x64
            && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }

        if mappedPrefix || translatedPrefix || compatiblePrefix || nat64Prefix {
            return isForbiddenIPv4Octets(bytes[12], bytes[13], bytes[14], bytes[15])
        }

        return false
    }
}

/// Разобранная magnet-ссылка. Содержит только безопасные компоненты.
struct TorrentMagnet: Equatable, Sendable {
    let infoHash: String
    let displayName: String?
    let trackers: [String]
    let webSeeds: [String]
    /// URI с трекерами/web seed — только для получения метаданных.
    let sanitizedURI: String
    /// URI без трекеров и web seed — безопасен для истории и задания.
    let historyURI: String
    let warnings: [String]
    let isPrivateHint: Bool

    static let maxLength = 16 * 1024

    static func parse(_ raw: String, policy: TorrentNetworkPolicy = .production) throws -> TorrentMagnet {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxLength else {
            throw TorrentParseError.tooLarge
        }
        guard trimmed.lowercased().hasPrefix("magnet:?") else {
            throw TorrentParseError.unsupported(L10n.t("this is not a magnet link"))
        }
        guard let components = URLComponents(string: trimmed) else {
            throw TorrentParseError.malformed(L10n.t("invalid magnet link"))
        }
        let items = components.queryItems ?? []
        guard !items.isEmpty else {
            throw TorrentParseError.malformed(L10n.t("magnet link has no parameters"))
        }

        var infoHash: String?
        var displayName: String?
        var v2Only = false
        var trackers: [String] = []
        var webSeeds: [String] = []
        var warnings: [String] = []

        for item in items {
            let name = item.name.lowercased()
            let value = item.value ?? ""
            switch name {
            case "xt":
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let hash = String(value.dropFirst("urn:btih:".count))
                    if let normalized = normalizeInfoHash(hash) {
                        if infoHash == nil { infoHash = normalized }
                    } else {
                        throw TorrentParseError.unsupported(L10n.t("invalid BTIH info hash"))
                    }
                } else if lower.hasPrefix("urn:btmh:") {
                    v2Only = true
                }
            case "dn":
                if displayName == nil {
                    let decoded = value.precomposedStringWithCanonicalMapping
                    let cleaned = decoded
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ")
                    if !cleaned.isEmpty, cleaned.utf8.count <= 512 {
                        displayName = cleaned
                    }
                }
            case "tr":
                if trackers.count >= 32 { continue }
                if policy.validateTracker(value) {
                    trackers.append(value)
                } else {
                    warnings.append(L10n.t("Local or invalid tracker was skipped."))
                }
            case "ws":
                if webSeeds.count >= 16 { continue }
                if policy.validateWebSeed(value) {
                    webSeeds.append(value)
                } else {
                    warnings.append(L10n.t("Local or invalid web seed was skipped."))
                }
            default:
                break
            }
        }

        guard let infoHash else {
            if v2Only {
                throw TorrentParseError.unsupported(L10n.t("BitTorrent v2 (btmh) is not supported by aria2 1.37"))
            }
            throw TorrentParseError.missingField("xt=urn:btih")
        }

        var safeItems: [String] = ["xt=urn%3Abtih%3A\(infoHash)"]
        var historyItems: [String] = ["xt=urn%3Abtih%3A\(infoHash)"]
        if let displayName, let encoded = percentEncode(displayName) {
            safeItems.append("dn=\(encoded)")
            historyItems.append("dn=\(encoded)")
        }
        for tracker in trackers {
            if let encoded = percentEncode(tracker) {
                safeItems.append("tr=\(encoded)")
            }
        }
        for seed in webSeeds {
            if let encoded = percentEncode(seed) {
                safeItems.append("ws=\(encoded)")
            }
        }

        return TorrentMagnet(
            infoHash: infoHash,
            displayName: displayName,
            trackers: trackers,
            webSeeds: webSeeds,
            sanitizedURI: "magnet:?" + safeItems.joined(separator: "&"),
            historyURI: "magnet:?" + historyItems.joined(separator: "&"),
            warnings: Array(Set(warnings)).sorted(),
            isPrivateHint: false
        )
    }

    static func normalizeInfoHash(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count == 40 {
            let lowered = value.lowercased()
            guard lowered.allSatisfy({ $0.isHexDigit }) else { return nil }
            return lowered
        }
        if value.count == 32 {
            guard let data = base32Decode(value), data.count == 20 else { return nil }
            return data.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    private static func base32Decode(_ raw: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var map: [Character: UInt8] = [:]
        for (index, character) in alphabet.enumerated() {
            map[character] = UInt8(index)
        }
        var buffer: UInt32 = 0
        var bits = 0
        var result = Data()
        for character in raw.uppercased() {
            guard let value = map[character] else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                result.append(UInt8((buffer >> UInt32(bits)) & 0xFF))
            }
        }
        return result
    }

    private static func percentEncode(_ value: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=%+#?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
    }
}
