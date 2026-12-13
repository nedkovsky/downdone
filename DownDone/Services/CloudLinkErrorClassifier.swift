import Foundation

/// Reason why a cloud or direct HTTP link must be opened in the isolated built-in browser.
enum CloudBrowserRequiredReason: String, Codable, Hashable, Sendable {
    case webPage
    case htmlInsteadOfFile
    case confirmationRequired
    case authorizationRequired
    case unsupportedFolder
    case unsupportedShareForm
}

/// Typed classification result for link resolution and engine failures (Stage 6.1).
enum CloudLinkResolutionDisposition: Hashable, Sendable {
    case directFile
    case browserRequired(reason: CloudBrowserRequiredReason, pageURL: URL, message: String)
    case temporaryURLRefreshNeeded(reason: String)
    case accessDeniedOrRemoved(reason: String, pageURL: URL?, canReplaceLink: Bool)
    case networkUnavailable(message: String)
    case policyBlocked(message: String)

    var isBrowserRequired: Bool {
        if case .browserRequired = self { return true }
        return false
    }

    var browserReason: CloudBrowserRequiredReason? {
        if case .browserRequired(let reason, _, _) = self { return reason }
        return nil
    }

    var browserPageURL: URL? {
        switch self {
        case .browserRequired(_, let pageURL, _):
            return pageURL
        case .accessDeniedOrRemoved(_, let pageURL, _):
            return pageURL
        case .directFile, .temporaryURLRefreshNeeded, .networkUnavailable, .policyBlocked:
            return nil
        }
    }

    var canOpenInBrowser: Bool {
        browserPageURL != nil
    }

    var canReplaceLink: Bool {
        switch self {
        case .accessDeniedOrRemoved(_, _, let canReplace):
            return canReplace
        case .temporaryURLRefreshNeeded:
            return true
        case .directFile, .browserRequired, .networkUnavailable, .policyBlocked:
            return false
        }
    }

    var userMessage: String {
        switch self {
        case .directFile:
            return ""
        case .browserRequired(_, _, let message):
            return message
        case .temporaryURLRefreshNeeded(let reason):
            return reason
        case .accessDeniedOrRemoved(let reason, _, _):
            return reason
        case .networkUnavailable(let message):
            return message
        case .policyBlocked(let message):
            return message
        }
    }
}

/// Pure truth-table classifier mapping resolver outputs, HTTP statuses, content types,
/// and errors to actionable user dispositions without resolver -> browser -> resolver loops.
enum CloudLinkErrorClassifier {
    static let maxTemporaryURLRefreshAttempts = 2

    static var defaultBrowserGuidance: String {
        L10n.t("To get this file, open the cloud page and click its download button.")
    }

    static func isHTMLContentType(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let normalized = raw
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized == "text/html" || normalized == "application/xhtml+xml"
    }

    static func isHTMLExpectedFile(fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return ext == "html" || ext == "htm" || ext == "xhtml" || ext == "mhtml"
    }

    /// Sniffs the start of a response body to reject disguised HTML pages when a binary file was expected.
    static func looksLikeHTMLPayload(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var prefix = data.prefix(512)
        if prefix.starts(with: [0xEF, 0xBB, 0xBF]) {
            prefix = prefix.dropFirst(3)
        }
        guard let decoded = String(data: prefix, encoding: .utf8) ?? String(data: prefix, encoding: .isoLatin1) else {
            return false
        }
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<!doctype html")
            || trimmed.hasPrefix("<html")
            || trimmed.hasPrefix("<head")
            || trimmed.hasPrefix("<body")
            || trimmed.hasPrefix("<script")
            || (trimmed.hasPrefix("<!--") && (trimmed.contains("<html") || trimmed.contains("<!doctype html")))
    }

    static func sanitizePageURL(
        _ url: URL?,
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) -> URL? {
        guard let url else { return nil }
        guard HTTPURLPolicy.isPotentiallyAllowed(url, allowLoopbackForTesting: allowLoopbackForTesting) else {
            return nil
        }
        return url
    }

    static func classify(
        resolved: ResolvedLink,
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) -> CloudLinkResolutionDisposition {
        guard resolved.resourceType == .webPage else {
            return .directFile
        }
        guard let pageURL = sanitizePageURL(
            resolved.normalizedURL,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) ?? sanitizePageURL(
            resolved.originalURL,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            return .policyBlocked(message: L10n.t("This link is blocked by the URL security policy."))
        }

        let rawReason = resolved.metadata["browserReason"] ?? resolved.payload["browserReason"]
        let reason: CloudBrowserRequiredReason
        if let rawReason, let parsed = CloudBrowserRequiredReason(rawValue: rawReason) {
            reason = parsed
        } else if resolved.metadata["manualConfirmation"] == "true" || resolved.payload["manualConfirmation"] == "true" {
            reason = .confirmationRequired
        } else {
            reason = .webPage
        }

        let message = resolved.metadata["browserMessage"] ?? defaultBrowserGuidance
        return .browserRequired(reason: reason, pageURL: pageURL, message: message)
    }

    static func classify(
        error: Error,
        url: URL?,
        httpStatus: Int? = nil,
        contentType: String? = nil,
        isTemporaryDirectURL: Bool = false,
        startedFromBrowser: Bool = false,
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) -> CloudLinkResolutionDisposition {
        // Policy violations always win and must never offer browser opening.
        if let policyError = error as? HTTPURLPolicyError {
            return .policyBlocked(message: policyError.localizedDescription)
        }
        if let publicError = error as? PublicAPIError, publicError == .redirectBlocked {
            return .policyBlocked(message: publicError.localizedDescription)
        }

        // If a candidate URL was provided and fails URL policy (and we aren't merely unable to parse an empty input),
        // refuse browser fallback as well.
        let safePageURL: URL?
        if let url {
            guard let validated = sanitizePageURL(url, allowLoopbackForTesting: allowLoopbackForTesting) else {
                return .policyBlocked(message: L10n.t("This link is blocked by the URL security policy."))
            }
            safePageURL = validated
        } else {
            safePageURL = nil
        }

        if isHTMLContentType(contentType) {
            if let safePageURL, !startedFromBrowser {
                return .browserRequired(
                    reason: .htmlInsteadOfFile,
                    pageURL: safePageURL,
                    message: defaultBrowserGuidance
                )
            }
            return .accessDeniedOrRemoved(
                reason: L10n.t("The link returned an HTML web page instead of the expected file."),
                pageURL: safePageURL,
                canReplaceLink: true
            )
        }

        if let status = httpStatus {
            if isTemporaryDirectURL && [401, 403, 407, 410].contains(status) {
                return .temporaryURLRefreshNeeded(
                    reason: L10n.t("The temporary download address expired; refreshing from the source link.")
                )
            }
            if status == 429 || (500...599).contains(status) {
                return .networkUnavailable(
                    message: L10n.f("The server is temporarily unavailable (HTTP %lld).", Int64(status))
                )
            }
        }

        if let cloudError = error as? CloudPublicLinkError {
            switch cloudError {
            case .authorizationRequired:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .authorizationRequired,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: cloudError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .unsupportedFolder(let details):
                if let safePageURL, !startedFromBrowser {
                    let message = details.isEmpty ? defaultBrowserGuidance : "\(defaultBrowserGuidance) \(details)"
                    return .browserRequired(
                        reason: .unsupportedFolder,
                        pageURL: safePageURL,
                        message: message
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: cloudError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .removed, .accessRestricted, .quotaExceeded:
                return .accessDeniedOrRemoved(
                    reason: cloudError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .temporarilyUnavailable:
                if isTemporaryDirectURL {
                    return .temporaryURLRefreshNeeded(reason: cloudError.localizedDescription)
                }
                return .networkUnavailable(message: cloudError.localizedDescription)
            case .tooManyRedirects, .resolveFailed:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .unsupportedShareForm,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: cloudError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .invalidLink:
                return .accessDeniedOrRemoved(
                    reason: cloudError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            }
        }

        if let resolverError = error as? HTTPResolverError {
            switch resolverError {
            case .accessDenied:
                if isTemporaryDirectURL {
                    return .temporaryURLRefreshNeeded(reason: resolverError.localizedDescription)
                }
                return .accessDeniedOrRemoved(
                    reason: resolverError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .notFound:
                if isTemporaryDirectURL && httpStatus == 410 {
                    return .temporaryURLRefreshNeeded(reason: resolverError.localizedDescription)
                }
                return .accessDeniedOrRemoved(
                    reason: resolverError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .serverError:
                return .networkUnavailable(message: resolverError.localizedDescription)
            case .unsupportedResource:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .unsupportedShareForm,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: resolverError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .invalidResponse:
                return .networkUnavailable(message: resolverError.localizedDescription)
            }
        }

        if let ariaError = error as? Aria2EngineError {
            switch ariaError {
            case .webPage:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .htmlInsteadOfFile,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: ariaError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .unsupportedResource:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .unsupportedShareForm,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: ariaError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            default:
                break
            }
        }

        if let engineError = error as? CloudPublicEngineError {
            switch engineError {
            case .directUnavailable:
                if isTemporaryDirectURL {
                    return .temporaryURLRefreshNeeded(reason: engineError.localizedDescription)
                }
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .confirmationRequired,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: engineError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .invalidSourceURL:
                return .accessDeniedOrRemoved(
                    reason: engineError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .browserRequired(let details):
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .webPage,
                        pageURL: safePageURL,
                        message: details.isEmpty ? defaultBrowserGuidance : details
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: engineError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .resolveFailed(let details):
                if isNetworkLikeMessage(details) {
                    return .networkUnavailable(message: engineError.localizedDescription)
                }
                return .accessDeniedOrRemoved(
                    reason: engineError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            }
        }

        if let apiError = error as? PublicAPIError {
            switch apiError {
            case .expiredDownloadLink:
                return .temporaryURLRefreshNeeded(reason: apiError.localizedDescription)
            case .authRequired:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .authorizationRequired,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .accessDeniedOrRemoved(
                    reason: apiError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .notFound, .accessDenied:
                return .accessDeniedOrRemoved(
                    reason: apiError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            case .network, .rateLimited, .server:
                return .networkUnavailable(message: apiError.localizedDescription)
            case .redirectBlocked:
                return .policyBlocked(message: apiError.localizedDescription)
            case .invalidLink, .unsupportedLink, .invalidResponse, .downloadLinkUnavailable, .unsafePath:
                return .accessDeniedOrRemoved(
                    reason: apiError.localizedDescription,
                    pageURL: safePageURL,
                    canReplaceLink: true
                )
            }
        }

        if let probeError = error as? HTTPProbeError {
            switch probeError {
            case .network:
                return .networkUnavailable(message: probeError.localizedDescription)
            case .tooManyRedirects, .bodyTooLarge, .invalidResponse:
                if let safePageURL, !startedFromBrowser {
                    return .browserRequired(
                        reason: .unsupportedShareForm,
                        pageURL: safePageURL,
                        message: defaultBrowserGuidance
                    )
                }
                return .networkUnavailable(message: probeError.localizedDescription)
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .networkConnectionLost, .dnsLookupFailed, .internationalRoamingOff,
                 .callIsActive, .dataNotAllowed:
                return .networkUnavailable(message: urlError.localizedDescription)
            default:
                break
            }
        }

        if isNetworkLikeMessage(error.localizedDescription) {
            return .networkUnavailable(message: error.localizedDescription)
        }

        return .accessDeniedOrRemoved(
            reason: error.localizedDescription,
            pageURL: safePageURL,
            canReplaceLink: true
        )
    }

    private static func isNetworkLikeMessage(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("offline")
            || lower.contains("internet")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("network")
            || lower.contains("dns")
            || lower.contains("connection reset")
            || lower.contains("could not connect")
            || lower.contains("temporarily unavailable")
    }
}
