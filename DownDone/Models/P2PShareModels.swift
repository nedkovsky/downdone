import Foundation

/// Константы и общие параметры протокола прямой P2P-передачи DownDone-P2P-v1.
enum P2PShareConstants {
    static let productionHost = "dd.denbych.com"
    static let legacyHost = "downdone.denbych.com"
    static let defaultBaseURL = URL(string: "https://dd.denbych.com")!
    static let defaultStunServers: [String] = ["stun:dd.denbych.com:3478"]

    static let protocolVersion: UInt8 = 0x01
    static let dataChannelLabel = "downdone-p2p-v1"

    static let defaultChunkSize = 65_536
    static let minChunkSize = 16_384
    static let tailHashLength = 65_536
    static let maxThumbnailBytes = 48 * 1024
    static let creditWindowBytes = 4 * 1024 * 1024
    static let creditGrantThreshold = 1024 * 1024
    static let bufferedLowThreshold = 256 * 1024
    static let bufferedHighWater = 1024 * 1024
    static let defaultResumeWindowSeconds: TimeInterval = 6 * 60 * 60
    static let localResumeRetentionSeconds: TimeInterval = 30 * 24 * 60 * 60
    static let maxShareDurationHours = 87_600
    static let connectTimeoutSeconds: TimeInterval = 25.0
    static let iceDisconnectGraceSeconds: TimeInterval = 6.0

    static var natFailureMessage: String {
        L10n.t("Could not establish a direct connection between networks (router or firewall restriction). Files are not sent through the server.")
    }
}

/// Разобранная одноразовая P2P-ссылка.
/// ВАЖНО: `CustomStringConvertible` и `CustomDebugStringConvertible` всегда возвращают
/// `redactedURL` (без `#secret`), чтобы секрет не попал в логи или отчёты об ошибках.
struct P2PShareLink: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let sessionId: String
    let sessionIdBytes: Data
    let secretString: String
    let secretBytes: Data
    let baseURL: URL

    var redactedURL: URL {
        baseURL.appendingPathComponent("s").appendingPathComponent(sessionId)
    }

    var shareableURL: URL {
        var components = URLComponents(url: redactedURL, resolvingAgainstBaseURL: false)!
        components.fragment = secretString
        return components.url!
    }

    var deepLinkURL: URL {
        var components = URLComponents()
        components.scheme = "downdone"
        components.host = "share"
        components.queryItems = [URLQueryItem(name: "id", value: sessionId)]
        components.fragment = secretString
        return components.url!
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

    /// Проверяет, относится ли URL к формату одноразовой P2P-ссылки DownDone
    /// (`https://dd.denbych.com/s/<id>#<secret>` или `downdone://share?id=<id>#<secret>`,
    /// а также loopback в DEBUG / тестах).
    static func isShareURL(_ url: URL, allowLoopback: Bool = defaultAllowLoopback) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }

        if scheme == "downdone" {
            return url.host?.lowercased() == "share"
        }

        guard let host = url.host?.lowercased() else { return false }
        let path = url.path
        guard path.hasPrefix("/s/") else { return false }
        let rest = path.dropFirst(3)
        guard !rest.isEmpty, !rest.contains("/") else { return false }

        if scheme == "https" && [P2PShareConstants.productionHost, P2PShareConstants.legacyHost].contains(host) {
            return true
        }
        if allowLoopback && (scheme == "http" || scheme == "https") && isLoopbackHost(host) {
            return true
        }
        return false
    }

    static func parse(_ raw: String, allowLoopback: Bool = defaultAllowLoopback) throws -> P2PShareLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw P2PShareError.invalidLink(L10n.t("Invalid direct transfer link format."))
        }
        return try parse(url, allowLoopback: allowLoopback)
    }

    static func parse(_ url: URL, allowLoopback: Bool = defaultAllowLoopback) throws -> P2PShareLink {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            throw P2PShareError.invalidLink(L10n.t("Invalid direct transfer link format."))
        }

        let sessionId: String
        let baseURL: URL

        if scheme == "downdone" {
            guard components.host?.lowercased() == "share" else {
                throw P2PShareError.invalidLink(L10n.t("Unsupported downdone:// link."))
            }
            guard let id = components.queryItems?.first(where: { $0.name == "id" })?.value, !id.isEmpty else {
                throw P2PShareError.invalidLink(L10n.t("The link is missing a session identifier."))
            }
            sessionId = id
            if allowLoopback,
               let customBase = components.queryItems?.first(where: { $0.name == "base" })?.value,
               let customURL = URL(string: customBase),
               let customScheme = customURL.scheme?.lowercased(),
               (customScheme == "http" || customScheme == "https"),
               let customHost = customURL.host?.lowercased(),
               isLoopbackHost(customHost) {
                baseURL = customURL
            } else {
                baseURL = P2PSignalingClient.defaultBaseURL()
            }
        } else {
            guard let host = components.host?.lowercased() else {
                throw P2PShareError.invalidLink(L10n.t("The link is missing a host."))
            }
            let allowedHost: Bool
            if scheme == "https" && [P2PShareConstants.productionHost, P2PShareConstants.legacyHost].contains(host) {
                allowedHost = true
            } else if allowLoopback && (scheme == "http" || scheme == "https") && isLoopbackHost(host) {
                allowedHost = true
            } else {
                allowedHost = false
            }
            guard allowedHost else {
                throw P2PShareError.invalidLink(L10n.t("Unsupported direct transfer server."))
            }

            let path = components.path
            guard path.hasPrefix("/s/") else {
                throw P2PShareError.invalidLink(L10n.t("Invalid direct transfer link path."))
            }
            let id = String(path.dropFirst(3))
            guard !id.isEmpty, !id.contains("/") else {
                throw P2PShareError.invalidLink(L10n.t("Invalid session identifier."))
            }
            sessionId = id

            var baseComps = URLComponents()
            baseComps.scheme = scheme
            baseComps.host = components.host
            baseComps.port = components.port
            guard let constructed = baseComps.url else {
                throw P2PShareError.invalidLink(L10n.t("Could not determine signaling server address."))
            }
            baseURL = constructed
        }

        let sessionIdBytes: Data
        do {
            sessionIdBytes = try P2PCrypto.base64UrlDecode(sessionId)
        } catch {
            throw P2PShareError.invalidLink(L10n.t("Invalid session identifier (expected 16-byte base64url)."))
        }
        guard sessionIdBytes.count == 16 else {
            throw P2PShareError.invalidLink(L10n.t("Invalid session identifier length."))
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            throw P2PShareError.missingSecret
        }
        let secretBytes: Data
        do {
            secretBytes = try P2PCrypto.base64UrlDecode(fragment)
        } catch {
            throw P2PShareError.invalidLink(L10n.t("Invalid encryption key (#secret) in the link."))
        }
        guard secretBytes.count == 32 else {
            throw P2PShareError.invalidLink(L10n.t("Invalid encryption key length in the link."))
        }

        return P2PShareLink(
            sessionId: sessionId,
            sessionIdBytes: sessionIdBytes,
            secretString: fragment,
            secretBytes: secretBytes,
            baseURL: baseURL
        )
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1" || lower == "localhost" || lower == "::1" || lower == "[::1]"
    }
}

/// Описание одного файла в манифесте MANIFEST (0x20).
struct P2PFileEntry: Codable, Hashable, Sendable, Identifiable {
    let id: UInt32
    let relPath: String
    let size: UInt64
    let hasThumb: Bool?

    init(id: UInt32, relPath: String, size: UInt64, hasThumb: Bool? = nil) {
        self.id = id
        self.relPath = relPath
        self.size = size
        self.hasThumb = hasThumb
    }
}

/// Манифест передачи MANIFEST (0x20).
struct P2PManifest: Codable, Equatable, Sendable {
    let version: Int
    let shareName: String
    let totalSize: UInt64
    let isMultiFile: Bool
    let files: [P2PFileEntry]
    let supportsSelection: Bool?
    let supportsThumbnails: Bool?
    /// 64-hex resumeToken передаётся ТОЛЬКО при mode == 0x01 (initial). На mode == 0x02 всегда nil.
    let resumeToken: String?

    init(
        version: Int = 1,
        shareName: String,
        totalSize: UInt64,
        isMultiFile: Bool,
        files: [P2PFileEntry],
        supportsSelection: Bool? = nil,
        supportsThumbnails: Bool? = nil,
        resumeToken: String? = nil
    ) {
        self.version = version
        self.shareName = shareName
        self.totalSize = totalSize
        self.isMultiFile = isMultiFile
        self.files = files
        self.supportsSelection = supportsSelection
        self.supportsThumbnails = supportsThumbnails
        self.resumeToken = resumeToken
    }
}

struct P2PVerifiedFile: Codable, Equatable, Sendable {
    let fileId: UInt32
    let size: UInt64
    let sha256: String
}

/// Состояние исходящей P2P-раздачи в UI.
enum P2PShareSessionState: Equatable, Sendable {
    case creating
    case waitingForReceiver
    case handshaking
    case transferring
    case interrupted(resumeExpiresAt: Date?)
    case completed
    case revoked
    case expired
    case failed(String)

    var title: String {
        switch self {
        case .creating: L10n.t("Creating link…")
        case .waitingForReceiver: L10n.t("Waiting for receiver")
        case .handshaking: L10n.t("E2E handshake…")
        case .transferring: L10n.t("Transferring")
        case .interrupted: L10n.t("Interrupted · resumable")
        case .completed: L10n.t("Transfer completed")
        case .revoked: L10n.t("Revoked")
        case .expired: L10n.t("Expired")
        case .failed: L10n.t("Failed")
        }
    }

    var isActive: Bool {
        switch self {
        case .creating, .waitingForReceiver, .handshaking, .transferring, .interrupted:
            true
        case .completed, .revoked, .expired, .failed:
            false
        }
    }

    var isTerminal: Bool {
        !isActive
    }
}

/// Карточка исходящей сессии для UI («Поделиться»).
/// `description` никогда не содержит `shareableURL` или `#secret`.
struct P2PShareSessionItem: Identifiable, Equatable, Sendable, CustomStringConvertible {
    let id: UUID
    let sessionId: String
    let shareName: String
    var fileCount: Int
    var totalSize: UInt64
    var bytesSent: UInt64
    var speedBytesPerSec: Double?
    let shareableURL: URL
    let redactedURL: URL
    var state: P2PShareSessionState
    let createdAt: Date
    let idleExpiresAt: Date?
    var resumeExpiresAt: Date?
    var errorMessage: String?
    var sourceURLs: [URL] = []
    var route: P2PTransportRoute? = nil
    var lastProgressAt: Date? = nil
    var isConnectivityError: Bool = false
    var durationHours: Int? = nil
    var isUnlimited: Bool = false

    var progress: Double {
        if case .completed = state { return 1.0 }
        guard totalSize > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalSize)))
    }

    var description: String {
        "P2PShareSessionItem(id=\(id), url=\(redactedURL.absoluteString), state=\(state.title))"
    }
}

/// Ошибки P2P-передачи с понятными русскими сообщениями.
enum P2PShareError: LocalizedError, Equatable, Sendable {
    case invalidLink(String)
    case missingSecret
    case natFailure
    case signalingFailed(code: String, message: String)
    case authFailed(String)
    case protocolError(String)
    case fileModifiedTOCTOU(String)
    case pathRejected(String)
    case symlinkEscape(String)
    case insufficientDiskSpace(required: UInt64, available: UInt64)
    case sha256Mismatch(String)
    case resumeExpired
    case transportUnavailable
    case cancelled
    case pausedByUser
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .invalidLink(let msg):
            msg
        case .missingSecret:
            L10n.t("The link is missing the encryption key (#secret). Copy the full link.")
        case .natFailure:
            P2PShareConstants.natFailureMessage
        case .signalingFailed(let code, let message):
            Self.localizedSignalingMessage(code: code, fallback: message)
        case .authFailed(let msg):
            msg
        case .protocolError(let msg):
            L10n.f("Transfer protocol error: %@", msg)
        case .fileModifiedTOCTOU(let path):
            L10n.f("Source file “%@” was modified on disk after creating the link. Transfer stopped.", path)
        case .pathRejected(let reason):
            L10n.f("Unsafe file path: %@", reason)
        case .symlinkEscape(let path):
            L10n.f("Symbolic link “%@” points outside the selected folder and was rejected.", path)
        case .insufficientDiskSpace(let required, let available):
            L10n.f(
                "Not enough free disk space (required %@, available %@).",
                FileSizeFormatter.string(for: Int64(min(required, UInt64(Int64.max)))),
                FileSizeFormatter.string(for: Int64(min(available, UInt64(Int64.max))))
            )
        case .sha256Mismatch(let path):
            L10n.f("SHA-256 checksum mismatch for file “%@”.", path)
        case .resumeExpired:
            L10n.t("The resume window (6 hours) has expired. Create a new link.")
        case .transportUnavailable:
            L10n.t("WebRTC DataChannel is unavailable in this build.")
        case .cancelled:
            L10n.t("Transfer cancelled.")
        case .pausedByUser:
            L10n.t("Transfer paused.")
        case .ioError(let msg):
            L10n.f("File read/write error: %@", msg)
        }
    }

    static func localizedSignalingMessage(code: String, fallback: String) -> String {
        switch code {
        case "SENDER_OFFLINE":
            L10n.t("Sender is currently offline. Ask them to open DownDone and keep the transfer active.")
        case "SESSION_NOT_FOUND":
            L10n.t("Link not found or has expired.")
        case "SESSION_EXPIRED":
            L10n.t("This one-time link has expired.")
        case "SESSION_COMPLETED":
            L10n.t("Transfer for this one-time link is already completed.")
        case "SESSION_REVOKED":
            L10n.t("The sender revoked this link.")
        case "SESSION_ALREADY_CLAIMED":
            L10n.t("This one-time link has already been claimed by another receiver.")
        case "SESSION_BUSY":
            L10n.t("Another receiver is already connected to this link.")
        case "AUTH_REJECTED":
            L10n.t("The encryption key in the link did not match. Check that the full link was copied.")
        case "RATE_LIMITED":
            L10n.t("Too many connection attempts. Wait a moment and try again.")
        default:
            fallback.isEmpty ? L10n.f("Signaling server error (%@).", code) : fallback
        }
    }
}
