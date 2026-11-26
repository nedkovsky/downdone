import Foundation

enum PublicURLPolicy {
    private static let publicHosts: Set<String> = [
        "disk.yandex.ru",
        "disk.yandex.com",
        "disk.yandex.kz",
        "disk.yandex.by",
        "disk.yandex.ua",
        "disk.yandex.com.tr",
        "yadi.sk"
    ]

    private static let yandexDownloadDomains = [
        "yandex.ru",
        "yandex.com",
        "yandex.net",
        "yandex.kz",
        "yandex.by",
        "yandex.ua",
        "yandex.com.tr",
        "yadi.sk"
    ]

    static func normalizePublicLink(_ raw: String) throws -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw PublicAPIError.invalidLink
        }
        if !value.contains("://") {
            value = "https://" + value
        }

        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host?.lowercased(),
              publicHosts.contains(host),
              components.user == nil,
              components.password == nil else {
            throw PublicAPIError.unsupportedLink
        }

        let path = components.path
        guard path.hasPrefix("/d/") || path.hasPrefix("/i/") else {
            throw PublicAPIError.unsupportedLink
        }

        var normalized = URLComponents()
        normalized.scheme = "https"
        normalized.host = host
        normalized.path = path
        guard let url = normalized.url else {
            throw PublicAPIError.invalidLink
        }
        return url.absoluteString
    }

    static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              !isIPAddress(host) else {
            return false
        }

        return yandexDownloadDomains.contains { domain in
            host == domain || host.hasSuffix("." + domain)
        }
    }

    static func isAllowedAPIURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "cloud-api.yandex.net"
    }

    static func safeLocalName(_ raw: String) -> String {
        var name = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")

        let controls = CharacterSet.controlCharacters
        name = String(name.unicodeScalars.filter { !controls.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if name.isEmpty || name == "." || name == ".." {
            name = "_" + name
        }
        if name.isEmpty {
            name = "_"
        }
        if name.utf8.count > 200 {
            let limited = name.utf8.prefix(200)
            name = String(decoding: limited, as: UTF8.self)
            if name.isEmpty { name = "_" }
        }
        return name
    }

    static func uniqueLocalName(_ desired: String, usedNames: inout Set<String>) -> String {
        let safe = safeLocalName(desired)
        let key = safe.lowercased()
        guard usedNames.contains(key) else {
            usedNames.insert(key)
            return safe
        }

        let nsName = safe as NSString
        let ext = nsName.pathExtension
        let base = ext.isEmpty ? safe : nsName.deletingPathExtension
        var counter = 2
        var candidate = ""
        repeat {
            candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            counter += 1
        } while usedNames.contains(candidate.lowercased())

        usedNames.insert(candidate.lowercased())
        return candidate
    }

    private static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part), value >= 0, value <= 255 else { return false }
            return true
        }
    }
}

enum PublicAPIError: LocalizedError, Equatable {
    case invalidLink
    case unsupportedLink
    case network(String)
    case notFound
    case accessDenied(String?)
    case authRequired
    case rateLimited
    case server(String)
    case invalidResponse
    case downloadLinkUnavailable
    case expiredDownloadLink
    case redirectBlocked
    case unsafePath

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            L10n.t("The link is empty or has an invalid format.")
        case .unsupportedLink:
            L10n.t("Only public Yandex Disk links are supported.")
        case .network(let details):
            L10n.f("Could not connect to Yandex Disk. %@", details)
        case .notFound:
            L10n.t("The public link was not found, has been deleted, or has expired.")
        case .accessDenied(let details):
            details ?? L10n.t("Access to the public resource is restricted.")
        case .authRequired:
            L10n.t("Yandex requires authorization to access this resource.")
        case .rateLimited:
            L10n.t("Yandex has temporarily rate-limited requests. Please try again later.")
        case .server(let details):
            L10n.f("Yandex Disk service is temporarily unavailable. %@", details)
        case .invalidResponse:
            L10n.t("Yandex returned an unexpected API response.")
        case .downloadLinkUnavailable:
            L10n.t("Could not get a direct download link.")
        case .expiredDownloadLink:
            L10n.t("The temporary download link has expired.")
        case .redirectBlocked:
            L10n.t("Download was redirected to a disallowed address.")
        case .unsafePath:
            L10n.t("An unsafe file or folder name was detected in the public resource.")
        }
    }
}
