import CryptoKit
import Foundation

enum SharedSpaceLinkError: Error, Equatable, Sendable {
    case invalidURL
    case unsupportedScheme
    case insecureOrigin
    case invalidSpaceIdentifier
    case invalidInviteIdentifier
    case querySecretForbidden
    case missingOrInvalidSecret
}

/// Parsed Shared Space invitation link.
/// `description` and `debugDescription` ALWAYS return `redactedURL` (without `#secret`)
/// so the invite secret is never leaked to logs, telemetry, or download history.
struct SharedSpaceInviteLink: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let spaceId: String
    let inviteId: String
    let secretString: String
    let secretBytes: Data
    let originURL: URL

    var redactedURL: URL {
        var components = URLComponents(url: originURL, resolvingAgainstBaseURL: false)!
        components.path = "/space/\(spaceId)"
        components.queryItems = [URLQueryItem(name: "i", value: inviteId)]
        components.fragment = nil
        return components.url!
    }

    var shareableURL: URL {
        var components = URLComponents(url: redactedURL, resolvingAgainstBaseURL: false)!
        components.fragment = secretString
        return components.url!
    }

    var deepLinkURL: URL {
        var components = URLComponents()
        components.scheme = "downdone"
        components.host = "space"
        components.queryItems = [
            URLQueryItem(name: "id", value: spaceId),
            URLQueryItem(name: "i", value: inviteId),
        ]
        components.fragment = secretString
        return components.url!
    }

    var inviteSecretHashHex: String {
        let digest = SHA256.hash(data: secretBytes)
        return P2PCrypto.bytesToHex(Data(digest))
    }

    var description: String { redactedURL.absoluteString }
    var debugDescription: String { redactedURL.absoluteString }

    static var defaultAllowLoopback: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static func generate(
        spaceId: String,
        inviteId: String,
        originURL: URL = P2PShareConstants.defaultBaseURL,
        allowLoopback: Bool = defaultAllowLoopback
    ) throws -> SharedSpaceInviteLink {
        try validateId(spaceId, minLen: 8, maxLen: 128, error: .invalidSpaceIdentifier)
        try validateId(inviteId, minLen: 4, maxLen: 128, error: .invalidInviteIdentifier)
        let normalizedOrigin = try normalizeOrigin(originURL, allowLoopback: allowLoopback)
        let secretBytes = P2PCrypto.randomBytes(count: 32)
        let secretString = P2PCrypto.base64UrlEncode(secretBytes)
        return SharedSpaceInviteLink(
            spaceId: spaceId,
            inviteId: inviteId,
            secretString: secretString,
            secretBytes: secretBytes,
            originURL: normalizedOrigin
        )
    }

    static func parse(_ raw: String, allowLoopback: Bool = defaultAllowLoopback) throws -> SharedSpaceInviteLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw SharedSpaceLinkError.invalidURL
        }
        return try parse(url, allowLoopback: allowLoopback)
    }

    static func parse(_ url: URL, allowLoopback: Bool = defaultAllowLoopback) throws -> SharedSpaceInviteLink {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            throw SharedSpaceLinkError.invalidURL
        }

        let queryItems = components.queryItems ?? []
        if queryItems.contains(where: {
            let k = $0.name.lowercased()
            return k == "secret" || k == "token" || k == "key"
        }) {
            throw SharedSpaceLinkError.querySecretForbidden
        }

        let spaceId: String
        let inviteId: String
        let originURL: URL

        if scheme == "downdone" {
            guard components.host?.lowercased() == "space" else {
                throw SharedSpaceLinkError.unsupportedScheme
            }
            guard let id = queryItems.first(where: { $0.name == "id" })?.value else {
                throw SharedSpaceLinkError.invalidSpaceIdentifier
            }
            guard let inv = queryItems.first(where: { $0.name == "i" })?.value else {
                throw SharedSpaceLinkError.invalidInviteIdentifier
            }
            try validateId(id, minLen: 8, maxLen: 128, error: .invalidSpaceIdentifier)
            try validateId(inv, minLen: 4, maxLen: 128, error: .invalidInviteIdentifier)
            spaceId = id
            inviteId = inv

            if let originRaw = queryItems.first(where: { $0.name == "origin" })?.value,
               let parsedOrigin = URL(string: originRaw) {
                originURL = try normalizeOrigin(parsedOrigin, allowLoopback: allowLoopback)
            } else {
                originURL = P2PShareConstants.defaultBaseURL
            }
        } else if scheme == "https" || scheme == "http" {
            let originCandidate = try normalizeOrigin(url, allowLoopback: allowLoopback)
            let path = components.path
            guard path.hasPrefix("/space/") else {
                throw SharedSpaceLinkError.invalidSpaceIdentifier
            }
            let rest = String(path.dropFirst("/space/".count))
            guard !rest.contains("/") else {
                throw SharedSpaceLinkError.invalidSpaceIdentifier
            }
            try validateId(rest, minLen: 8, maxLen: 128, error: .invalidSpaceIdentifier)
            guard let inv = queryItems.first(where: { $0.name == "i" })?.value else {
                throw SharedSpaceLinkError.invalidInviteIdentifier
            }
            try validateId(inv, minLen: 4, maxLen: 128, error: .invalidInviteIdentifier)
            spaceId = rest
            inviteId = inv
            originURL = originCandidate
        } else {
            throw SharedSpaceLinkError.unsupportedScheme
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            throw SharedSpaceLinkError.missingOrInvalidSecret
        }
        let secretBytes: Data
        do {
            secretBytes = try P2PCrypto.base64UrlDecode(fragment)
        } catch {
            throw SharedSpaceLinkError.missingOrInvalidSecret
        }
        guard secretBytes.count >= 32 else {
            throw SharedSpaceLinkError.missingOrInvalidSecret
        }

        return SharedSpaceInviteLink(
            spaceId: spaceId,
            inviteId: inviteId,
            secretString: fragment,
            secretBytes: secretBytes,
            originURL: originURL
        )
    }

    private static func normalizeOrigin(_ url: URL, allowLoopback: Bool) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            throw SharedSpaceLinkError.invalidURL
        }
        guard components.user == nil && components.password == nil else {
            throw SharedSpaceLinkError.insecureOrigin
        }
        if scheme == "https" {
            // Valid HTTPS origin (with optional explicit port)
        } else if scheme == "http" {
            guard allowLoopback && isLoopbackHost(host) else {
                throw SharedSpaceLinkError.insecureOrigin
            }
        } else {
            throw SharedSpaceLinkError.unsupportedScheme
        }

        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        guard let normalized = origin.url else {
            throw SharedSpaceLinkError.invalidURL
        }
        return normalized
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    private static func validateId(
        _ value: String,
        minLen: Int,
        maxLen: Int,
        error: SharedSpaceLinkError
    ) throws {
        guard value.count >= minLen && value.count <= maxLen else {
            throw error
        }
        for scalar in value.unicodeScalars {
            let valid = ("A"..."Z").contains(scalar)
                || ("a"..."z").contains(scalar)
                || ("0"..."9").contains(scalar)
                || scalar == "-"
                || scalar == "_"
            if !valid {
                throw error
            }
        }
    }
}
