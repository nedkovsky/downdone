import Foundation

@main
struct VerifyStage6CloudLinks {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let page = URL(string: "https://example.test/page")!
        let guidance = CloudLinkErrorClassifier.defaultBrowserGuidance

        // MARK: - Error classification table

        struct ErrorRow {
            let label: String
            let error: any Error
            let url: URL?
            let httpStatus: Int?
            let contentType: String?
            let isTemporaryDirectURL: Bool
            let startedFromBrowser: Bool
            let expected: ExpectedDisposition
        }

        let errorRows: [ErrorRow] = [
            // Expired temporary direct URL -> refresh from the source link.
            ErrorRow(
                label: "HTTPResolverError.accessDenied + temporary direct URL -> temporary refresh",
                error: HTTPResolverError.accessDenied,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: true,
                startedFromBrowser: false,
                expected: .temporaryURLRefreshNeeded
            ),
            ErrorRow(
                label: "PublicAPIError.expiredDownloadLink -> temporary refresh",
                error: PublicAPIError.expiredDownloadLink,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .temporaryURLRefreshNeeded
            ),
            ErrorRow(
                label: "temporary direct URL HTTP 401 -> temporary refresh",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: 401,
                contentType: nil,
                isTemporaryDirectURL: true,
                startedFromBrowser: false,
                expected: .temporaryURLRefreshNeeded
            ),
            ErrorRow(
                label: "temporary direct URL HTTP 403 -> temporary refresh",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: 403,
                contentType: nil,
                isTemporaryDirectURL: true,
                startedFromBrowser: false,
                expected: .temporaryURLRefreshNeeded
            ),
            ErrorRow(
                label: "temporary direct URL HTTP 410 -> temporary refresh",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: 410,
                contentType: nil,
                isTemporaryDirectURL: true,
                startedFromBrowser: false,
                expected: .temporaryURLRefreshNeeded
            ),

            // Confirmation / login / unsupported folder / web page -> browser.
            ErrorRow(
                label: "CloudPublicLinkError.authorizationRequired -> browser authorization",
                error: CloudPublicLinkError.authorizationRequired,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .browserRequired(
                    reason: .authorizationRequired,
                    pageURL: page,
                    messageContains: nil
                )
            ),
            ErrorRow(
                label: "CloudPublicLinkError.unsupportedFolder -> browser unsupportedFolder",
                error: CloudPublicLinkError.unsupportedFolder("folder note"),
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .browserRequired(
                    reason: .unsupportedFolder,
                    pageURL: page,
                    messageContains: "folder note"
                )
            ),
            ErrorRow(
                label: "text/html content type -> browser htmlInsteadOfFile",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: nil,
                contentType: "text/html; charset=utf-8",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .browserRequired(
                    reason: .htmlInsteadOfFile,
                    pageURL: page,
                    messageContains: guidance
                )
            ),
            ErrorRow(
                label: "Aria2EngineError.webPage -> browser htmlInsteadOfFile",
                error: Aria2EngineError.webPage,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .browserRequired(
                    reason: .htmlInsteadOfFile,
                    pageURL: page,
                    messageContains: guidance
                )
            ),

            // Loop prevention: a browser-started session must not be sent back to the browser.
            ErrorRow(
                label: "startedFromBrowser + authorizationRequired -> access denied (no loop)",
                error: CloudPublicLinkError.authorizationRequired,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: true,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "startedFromBrowser + text/html -> access denied (no loop)",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: nil,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: true,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "startedFromBrowser + Aria2EngineError.webPage -> access denied (no loop)",
                error: Aria2EngineError.webPage,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: true,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),

            // Access denied / removed / quota exceeded -> replace link, keep safe page URL.
            ErrorRow(
                label: "CloudPublicLinkError.removed -> access denied with page URL",
                error: CloudPublicLinkError.removed,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "CloudPublicLinkError.accessRestricted -> access denied with page URL",
                error: CloudPublicLinkError.accessRestricted,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "CloudPublicLinkError.quotaExceeded -> access denied with page URL",
                error: CloudPublicLinkError.quotaExceeded,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "PublicAPIError.notFound -> access denied with page URL",
                error: PublicAPIError.notFound,
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: page)
            ),
            ErrorRow(
                label: "PublicAPIError.notFound without URL -> access denied without page URL",
                error: PublicAPIError.notFound,
                url: nil,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .accessDeniedOrRemoved(canReplaceLink: true, pageURL: nil)
            ),

            // Offline / network failures.
            ErrorRow(
                label: "URLError.notConnectedToInternet -> network unavailable",
                error: URLError(.notConnectedToInternet),
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .networkUnavailable
            ),
            ErrorRow(
                label: "HTTPProbeError.network(timeout) -> network unavailable",
                error: HTTPProbeError.network("timeout"),
                url: page,
                httpStatus: nil,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .networkUnavailable
            ),
            ErrorRow(
                label: "HTTP 503 -> network unavailable",
                error: URLError(.badServerResponse),
                url: page,
                httpStatus: 503,
                contentType: nil,
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .networkUnavailable
            ),

            // URL policy always wins, even with a status/content type suggesting browser help.
            ErrorRow(
                label: "HTTPURLPolicyError.privateAddress -> policy blocked over HTTP 503 and HTML",
                error: HTTPURLPolicyError.privateAddress("127.0.0.1"),
                url: page,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            ),
            ErrorRow(
                label: "HTTPURLPolicyError.unsupportedScheme -> policy blocked over HTTP 503 and HTML",
                error: HTTPURLPolicyError.unsupportedScheme,
                url: page,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            ),
            ErrorRow(
                label: "http://localhost/file URL -> policy blocked over HTTP 503 and HTML",
                error: CloudPublicLinkError.authorizationRequired,
                url: URL(string: "http://localhost/file")!,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            ),
            ErrorRow(
                label: "http://127.0.0.1/a.zip URL -> policy blocked over HTTP 503 and HTML",
                error: CloudPublicLinkError.authorizationRequired,
                url: URL(string: "http://127.0.0.1/a.zip")!,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            ),
            ErrorRow(
                label: "javascript:alert(1) URL -> policy blocked over HTTP 503 and HTML",
                error: CloudPublicLinkError.authorizationRequired,
                url: URL(string: "javascript:alert(1)")!,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            ),
            ErrorRow(
                label: "file:///etc/passwd URL -> policy blocked over HTTP 503 and HTML",
                error: CloudPublicLinkError.authorizationRequired,
                url: URL(string: "file:///etc/passwd")!,
                httpStatus: 503,
                contentType: "text/html",
                isTemporaryDirectURL: false,
                startedFromBrowser: false,
                expected: .policyBlocked
            )
        ]

        for row in errorRows {
            let disposition = CloudLinkErrorClassifier.classify(
                error: row.error,
                url: row.url,
                httpStatus: row.httpStatus,
                contentType: row.contentType,
                isTemporaryDirectURL: row.isTemporaryDirectURL,
                startedFromBrowser: row.startedFromBrowser,
                allowLoopbackForTesting: false
            )
            check(matches(row.expected, disposition), row.label)
            if case .policyBlocked = row.expected {
                check(!disposition.canOpenInBrowser, "\(row.label) — browser fallback is disabled")
            }
        }

        // MARK: - Resolved web-page table

        func resolvedPage(
            metadata: [String: String] = [:],
            payload: [String: String] = [:],
            url: URL = page
        ) -> ResolvedLink {
            ResolvedLink(
                providerID: .http,
                originalURL: url,
                normalizedURL: url,
                resourceType: .webPage,
                name: "page",
                size: nil,
                metadata: metadata,
                availableActions: .browse,
                payload: payload
            )
        }

        let resolvedRows: [(String, ResolvedLink, CloudBrowserRequiredReason)] = [
            (
                "ResolvedLink(.webPage) -> browser webPage",
                resolvedPage(),
                .webPage
            ),
            (
                "ResolvedLink manualConfirmation -> browser confirmationRequired",
                resolvedPage(metadata: ["manualConfirmation": "true"]),
                .confirmationRequired
            ),
            (
                "ResolvedLink browserReason authorizationRequired -> browser authorization",
                resolvedPage(metadata: ["browserReason": "authorizationRequired"]),
                .authorizationRequired
            ),
            (
                "ResolvedLink browserReason unsupportedFolder -> browser unsupportedFolder",
                resolvedPage(metadata: ["browserReason": "unsupportedFolder"]),
                .unsupportedFolder
            )
        ]

        for (label, resolved, reason) in resolvedRows {
            let disposition = CloudLinkErrorClassifier.classify(
                resolved: resolved,
                allowLoopbackForTesting: false
            )
            check(
                matches(
                    .browserRequired(reason: reason, pageURL: page, messageContains: nil),
                    disposition
                ),
                label
            )
        }

        let directResolved = ResolvedLink(
            providerID: .http,
            originalURL: page,
            normalizedURL: page,
            resourceType: .file,
            name: "file.bin",
            size: 1024,
            metadata: [:],
            availableActions: .download,
            payload: [:]
        )
        check(
            matches(.directFile, CloudLinkErrorClassifier.classify(resolved: directResolved, allowLoopbackForTesting: false)),
            "ResolvedLink(.file) -> directFile"
        )

        let blockedResolved = resolvedPage(url: URL(string: "http://127.0.0.1/page")!)
        check(
            matches(.policyBlocked, CloudLinkErrorClassifier.classify(resolved: blockedResolved, allowLoopbackForTesting: false)),
            "ResolvedLink(.webPage) with private URL -> policyBlocked"
        )

        // MARK: - HTML content type and payload sniffing table

        let contentTypeRows: [(String, String?, Bool)] = [
            ("text/html", "text/html", true),
            ("text/html; charset=utf-8", "text/html; charset=utf-8", true),
            ("application/xhtml+xml", "application/xhtml+xml", true),
            ("application/pdf", "application/pdf", false),
            ("application/zip", "application/zip", false),
            ("nil content type", nil, false)
        ]
        for (label, contentType, expected) in contentTypeRows {
            check(
                CloudLinkErrorClassifier.isHTMLContentType(contentType) == expected,
                "isHTMLContentType: \(label)"
            )
        }

        let htmlPayloadRows: [(String, Data)] = [
            ("<!DOCTYPE html> payload", Data("<!DOCTYPE html><html></html>".utf8)),
            ("<html> payload", Data("<html><body></body></html>".utf8)),
            ("UTF-8 BOM + <head> payload", Data([0xEF, 0xBB, 0xBF]) + Data("<head><title>x</title></head>".utf8)),
            ("<body> payload", Data("<body></body>".utf8)),
            ("<script> payload", Data("<script>alert(1)</script>".utf8)),
            ("HTML comment with doctype payload", Data("<!-- note --><!DOCTYPE html>".utf8))
        ]
        for (label, payload) in htmlPayloadRows {
            check(CloudLinkErrorClassifier.looksLikeHTMLPayload(payload), "looksLikeHTMLPayload: \(label)")
        }

        let binaryPayloadRows: [(String, Data)] = [
            ("PDF payload", Data([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37])),
            ("ZIP payload", Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])),
            ("empty payload", Data())
        ]
        for (label, payload) in binaryPayloadRows {
            check(!CloudLinkErrorClassifier.looksLikeHTMLPayload(payload), "looksLikeHTMLPayload: \(label) is binary")
        }

        // HTML names are expected files; binary names are not.
        let expectedFileRows: [(String, Bool)] = [
            ("page.html", true),
            ("page.HTM", true),
            ("page.xhtml", true),
            ("page.mhtml", true),
            ("archive.zip", false),
            ("document.pdf", false),
            ("payload.bin", false)
        ]
        for (fileName, expected) in expectedFileRows {
            check(
                CloudLinkErrorClassifier.isHTMLExpectedFile(fileName: fileName) == expected,
                "isHTMLExpectedFile: \(fileName)"
            )
        }

        VerifyStage6BrowserFixtures.run(check: check)
        await VerifyStage6IdentityFixtures.run(check: check)
        await VerifyStage6RecoveryFixtures.run(check: check)
        await VerifyStage6BenchmarkFixtures.run(check: check)

        print(failures == 0 ? "OK: verify-stage6-cloud-links" : "FAIL: verify-stage6-cloud-links (\(failures) failed)")
        exit(failures == 0 ? 0 : 1)
    }
}

private enum ExpectedDisposition {
    case directFile
    case temporaryURLRefreshNeeded
    case browserRequired(reason: CloudBrowserRequiredReason, pageURL: URL?, messageContains: String?)
    case accessDeniedOrRemoved(canReplaceLink: Bool, pageURL: URL?)
    case networkUnavailable
    case policyBlocked
}

private func matches(_ expected: ExpectedDisposition, _ actual: CloudLinkResolutionDisposition) -> Bool {
    switch (expected, actual) {
    case (.directFile, .directFile):
        return true
    case (.temporaryURLRefreshNeeded, .temporaryURLRefreshNeeded):
        return true
    case let (.browserRequired(expectedReason, expectedPageURL, expectedMessage), .browserRequired(reason, pageURL, message)):
        guard reason == expectedReason, pageURL == expectedPageURL else { return false }
        if let expectedMessage, !message.contains(expectedMessage) { return false }
        return true
    case let (.accessDeniedOrRemoved(expectedCanReplace, expectedPageURL), .accessDeniedOrRemoved(_, pageURL, canReplace)):
        return canReplace == expectedCanReplace && pageURL == expectedPageURL
    case (.networkUnavailable, .networkUnavailable):
        return true
    case (.policyBlocked, .policyBlocked):
        return !actual.canOpenInBrowser
    default:
        return false
    }
}
