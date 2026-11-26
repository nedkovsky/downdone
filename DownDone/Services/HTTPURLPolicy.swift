import Darwin
import Foundation

enum HTTPURLPolicyError: LocalizedError, Equatable {
    case invalidURL
    case unsupportedScheme
    case credentialsNotAllowed
    case forbiddenHost(String)
    case privateAddress(String)
    case unresolvedHost(String)
    case tooLong

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            L10n.t("The URL has an invalid format.")
        case .unsupportedScheme:
            L10n.t("Only HTTP and HTTPS are allowed.")
        case .credentialsNotAllowed:
            L10n.t("URLs containing a username or password are not supported.")
        case .forbiddenHost(let host):
            L10n.f("Address \"%@\" is forbidden by security policy.", host)
        case .privateAddress(let address):
            L10n.f("Address \"%@\" resolves to a local or reserved network and is blocked.", address)
        case .unresolvedHost(let host):
            L10n.f("Could not resolve IP address for host \"%@\".", host)
        case .tooLong:
            L10n.t("The URL is too long.")
        }
    }
}

/// Проверка HTTP/HTTPS-ссылок до сетевого запроса.
/// Это best-effort защита от SSRF: проверяются схема, host, IP-литералы
/// и все адреса, которые возвращает системный DNS. Полную защиту от
/// DNS rebinding на уровне URLSession гарантировать нельзя.
enum HTTPURLPolicy {
    private static let maxURLLength = 16_384

    /// Только для локального тестового сервера в DEBUG-сборке.
    /// В Release-сборке всегда false; обычный запуск не включает loopback.
    static var debugAllowsLoopbackForTesting: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["YD_ALLOW_LOOPBACK_HTTP"] == "1"
        #else
        false
        #endif
    }
    private static let localHostNames: Set<String> = [
        "localhost",
        "metadata",
        "instance-data",
        "metadata.google.internal",
        "metadata.google.internal.",
        "metadata.goog",
        "host.docker.internal",
        "gateway.docker.internal",
        "docker.for.mac.host.internal",
        "kubernetes.default",
        "kubernetes.default.svc"
    ]

    static func normalizedURL(from raw: String, allowLoopbackForTesting: Bool = false) throws -> URL {
        guard raw.utf8.count <= maxURLLength else {
            throw HTTPURLPolicyError.tooLong
        }

        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw HTTPURLPolicyError.invalidURL
        }
        if !value.contains("://") {
            value = "https://" + value
        }

        guard var components = URLComponents(string: value) else {
            throw HTTPURLPolicyError.invalidURL
        }
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw HTTPURLPolicyError.unsupportedScheme
        }
        guard let host = components.host,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HTTPURLPolicyError.invalidURL
        }
        guard components.user == nil, components.password == nil else {
            throw HTTPURLPolicyError.credentialsNotAllowed
        }

        components.scheme = scheme
        components.host = host.lowercased()
        components.fragment = nil

        guard let url = components.url else {
            throw HTTPURLPolicyError.invalidURL
        }
        try validate(url, allowLoopbackForTesting: allowLoopbackForTesting)
        return url
    }

    static func validate(_ url: URL, allowLoopbackForTesting: Bool = false) throws {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw HTTPURLPolicyError.unsupportedScheme
        }
        guard url.user == nil, url.password == nil else {
            throw HTTPURLPolicyError.credentialsNotAllowed
        }
        guard let host = url.host, !host.isEmpty else {
            throw HTTPURLPolicyError.invalidURL
        }
        try validateHostSyntax(host, allowLoopbackForTesting: allowLoopbackForTesting)
    }

    static func isPotentiallyAllowed(_ url: URL, allowLoopbackForTesting: Bool = false) -> Bool {
        (try? validate(url, allowLoopbackForTesting: allowLoopbackForTesting)) != nil
    }

    /// Проверяет host и фактические DNS-адреса. Используется перед каждым
    /// запросом и перед запуском aria2.
    static func validateForRequest(_ url: URL, allowLoopbackForTesting: Bool = false) async throws {
        try validate(url, allowLoopbackForTesting: allowLoopbackForTesting)
        guard let host = url.host else {
            throw HTTPURLPolicyError.invalidURL
        }
        try validateHostSyntax(host, allowLoopbackForTesting: allowLoopbackForTesting)

        if allowLoopbackForTesting && isLoopbackHost(host) {
            return
        }

        if isIPAddress(host) {
            if isForbiddenIPAddress(host) {
                throw HTTPURLPolicyError.privateAddress(host)
            }
            return
        }

        let addresses = try await resolveAddresses(host)
        guard !addresses.isEmpty else {
            throw HTTPURLPolicyError.unresolvedHost(host)
        }
        for address in addresses {
            if isForbiddenIPAddress(address) {
                throw HTTPURLPolicyError.privateAddress(address)
            }
        }
    }

    /// Возвращает один уже проверенный IP-адрес для подключения.
    /// Нужен локальному proxy aria2, чтобы соединение шло на тот же адрес,
    /// который прошёл проверку, без повторного DNS-резолва.
    static func validatedAddress(
        for host: String,
        allowLoopbackForTesting: Bool = false
    ) async throws -> String {
        try validateHostSyntax(host, allowLoopbackForTesting: allowLoopbackForTesting)
        if allowLoopbackForTesting && isLoopbackHost(host) {
            return host
        }
        if isIPAddress(host) {
            guard !isForbiddenIPAddress(host) else {
                throw HTTPURLPolicyError.privateAddress(host)
            }
            return host
        }
        let addresses = try await resolveAddresses(host)
        guard let address = addresses.first(where: { !isForbiddenIPAddress($0) }) else {
            if let first = addresses.first {
                throw HTTPURLPolicyError.privateAddress(first)
            }
            throw HTTPURLPolicyError.unresolvedHost(host)
        }
        return address
    }

    static func validateHostSyntax(_ rawHost: String, allowLoopbackForTesting: Bool = false) throws {
        let host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))

        guard !host.isEmpty else {
            throw HTTPURLPolicyError.invalidURL
        }
        if allowLoopbackForTesting && isLoopbackHost(host) {
            return
        }
        guard !host.contains("%") else {
            throw HTTPURLPolicyError.forbiddenHost(host)
        }

        if isIPAddress(host) {
            if isForbiddenIPAddress(host) {
                throw HTTPURLPolicyError.privateAddress(host)
            }
            return
        }

        if localHostNames.contains(host)
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal") {
            throw HTTPURLPolicyError.forbiddenHost(host)
        }
    }


    private static func isLoopbackHost(_ host: String) -> Bool {
        if host == "localhost" { return true }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let bytes = withUnsafeBytes(of: ipv4.s_addr) { Array($0) }
            return bytes.first == 127
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            return bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        }
        return false
    }

    static func isIPAddress(_ host: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, host, &ipv6) == 1
    }

    static func isForbiddenIPAddress(_ raw: String) -> Bool {
        var address = raw
        if let percentIndex = address.firstIndex(of: "%") {
            address = String(address[..<percentIndex])
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            return isForbiddenIPv4(ipv4)
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, address, &ipv6) == 1 {
            return isForbiddenIPv6(ipv6)
        }

        return true
    }

    private static func isForbiddenIPv4(_ address: in_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address.s_addr) { Array($0) }
        guard bytes.count == 4 else { return true }
        let a = bytes[0]
        let b = bytes[1]
        let c = bytes[2]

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
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return true }

        let isAllZero = bytes.allSatisfy { $0 == 0 }
        if isAllZero { return true }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        if bytes[0] == 0xFF { return true }
        if (bytes[0] & 0xFE) == 0xFC { return true }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }

        // IPv4-mapped (::ffff:a.b.c.d), IPv4-compatible и NAT64.
        let mappedPrefix = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF
            && bytes[11] == 0xFF
        let compatiblePrefix = bytes[0..<12].allSatisfy { $0 == 0 }
        let nat64Prefix = bytes[0] == 0x00 && bytes[1] == 0x64
            && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }

        if mappedPrefix || compatiblePrefix || nat64Prefix {
            let embedded = in_addr(s_addr: in_addr_t(bytes[12]) << 24
                | in_addr_t(bytes[13]) << 16
                | in_addr_t(bytes[14]) << 8
                | in_addr_t(bytes[15]))
            return isForbiddenIPv4(embedded)
        }

        return false
    }

    private static func resolveAddresses(_ host: String) async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            try resolveAddressesSynchronously(host)
        }.value
    }

    private static func resolveAddressesSynchronously(_ host: String) throws -> [String] {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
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
}
