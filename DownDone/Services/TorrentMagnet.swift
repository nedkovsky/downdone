import Darwin
import Foundation

/// Политика сетевых адресов для BitTorrent. Это не полноценная сетевая
/// изоляция: она отсекает очевидно локальные/служебные адреса в трекерах,
/// web seed и magnet-ссылках, но не перехватывает DNS-ответы и трафик
/// extractor'ов. Для HTTP-загрузок продолжает действовать отдельный SSRF-прокси.
struct TorrentNetworkPolicy: Sendable {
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

    func isAllowedHost(_ host: String) -> Bool {
        if allowLocalForTesting { return true }
        return !Self.isLocalOrServiceHost(host)
    }

    static func isLocalOrServiceHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }
        if host == "0.0.0.0" || host == "::" || host == "::1" {
            return true
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let value = UInt32(bigEndian: ipv4.s_addr)
            let a = (value >> 24) & 0xFF
            let b = (value >> 16) & 0xFF
            switch (a, b) {
            case (10, _), (127, _), (0, _), (255, _):
                return true
            case (169, 254):
                return true
            case (172, 16...31):
                return true
            case (192, 168):
                return true
            case (100, 64...127):
                return true
            case (198, 18...19):
                return true
            case (224...239, _):
                return true
            default:
                return false
            }
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            // ::1, ::, link-local fe80::/10, unique-local fc00::/7,
            // multicast ff00::/8.
            if bytes.allSatisfy({ $0 == 0 }) { return true }
            if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes.last == 1 { return true }
            if bytes[0] == 0xFE, (bytes[1] & 0xC0) == 0x80 { return true }
            if (bytes[0] & 0xFE) == 0xFC { return true }
            if bytes[0] == 0xFF { return true }
            return false
        }

        // Имя хоста: отсекаем очевидные локальные суффиксы и пустые метки.
        if host.hasSuffix(".localdomain") || host.hasSuffix(".lan") || host.hasSuffix(".home") {
            return true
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
