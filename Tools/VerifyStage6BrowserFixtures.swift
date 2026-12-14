import Foundation

/// Network-free stage 6 fixtures for browser download detection, deduplication,
/// and history source sanitisation.
enum VerifyStage6BrowserFixtures {
    @MainActor
    static func run(check: (Bool, String) -> Void) {
        // MARK: - Google Drive confirmation form

        let confirmationForm = """
        <form action="https://example.test/download"><input name="confirm" value="t"><input name="uuid" value="u-1"></form>
        """
        let fields = GoogleDrivePublicResolver.extractFormFields(confirmationForm)
        check(
            fields.contains { $0.0 == "confirm" && $0.1 == "t" },
            "confirmation form: confirm=t is extracted"
        )
        check(
            fields.contains { $0.0 == "uuid" && $0.1 == "u-1" },
            "confirmation form: uuid is extracted"
        )

        let confirmationPage = """
        <html><head><title>Google Drive - Virus scan warning</title></head><body>\(confirmationForm)</body></html>
        """
        if case .confirm(let uuid) = GoogleDrivePublicResolver.classifyDriveHTML(confirmationPage) {
            check(uuid == "u-1", "confirmation form: classifyDriveHTML returns .confirm(uuid:)")
        } else {
            check(false, "confirmation form: classifyDriveHTML returns .confirm")
        }

        // MARK: - Login / cookie gate

        let loginGate = "<a href=\"https://accounts.google.com/ServiceLogin\">Sign in</a>"
        check(
            GoogleDrivePublicResolver.classifyDriveHTML(loginGate) == .loginRequired,
            "login/cookie gate: classifyDriveHTML returns .loginRequired"
        )
        let loginDocument = "<html><body>\(loginGate)</body></html>"
        check(
            CloudLinkErrorClassifier.looksLikeHTMLPayload(Data(loginDocument.utf8)),
            "login/cookie gate: login document sniffs as HTML"
        )
        check(
            !CloudLinkErrorClassifier.looksLikeHTMLPayload(Data(loginGate.utf8)),
            "login/cookie gate: bare anchor is not a full HTML document"
        )

        // MARK: - JavaScript / target=_blank download triggers

        let windowOpenTrigger = "<script>window.open(\"https://example.test/dl.bin\")</script>"
        check(
            CloudLinkErrorClassifier.looksLikeHTMLPayload(Data(windowOpenTrigger.utf8)),
            "window.open trigger: script payload sniffs as HTML"
        )
        let blankTargetTrigger = """
        <html><body><a href="https://example.test/dl.bin" target="_blank">Download</a></body></html>
        """
        check(
            CloudLinkErrorClassifier.looksLikeHTMLPayload(Data(blankTargetTrigger.utf8)),
            "target=_blank trigger: page payload sniffs as HTML"
        )

        // MARK: - Disguised HTML file vs. binary archive

        let bom = Data([0xEF, 0xBB, 0xBF])
        let fakeHTMLFile = bom + Data("<!doctype html><html><body>login</body></html>".utf8)
        check(
            CloudLinkErrorClassifier.looksLikeHTMLPayload(fakeHTMLFile),
            "HTML-as-file: UTF-8 BOM + <!doctype html> is detected"
        )

        let zipSignature = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
        check(
            !CloudLinkErrorClassifier.looksLikeHTMLPayload(zipSignature),
            "ZIP folder archive signature is not HTML"
        )

        // MARK: - Browser download deduplicator

        let fileURL = URL(string: "https://example.test/file.bin")
        let otherURL = URL(string: "https://example.test/other.bin")
        var deduplicator = BrowserDownloadEventDeduplicator()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        check(
            deduplicator.shouldAccept(url: fileURL, suggestedFilename: "file.bin", now: t0) == .accept,
            "deduplicator: first trigger is accepted"
        )
        check(
            deduplicator.shouldAccept(
                url: fileURL,
                suggestedFilename: "file.bin",
                now: t0.addingTimeInterval(0.5)
            ) == .duplicateIgnored,
            "deduplicator: duplicate within 0.5s is ignored"
        )
        check(
            deduplicator.shouldAccept(
                url: otherURL,
                suggestedFilename: "other.bin",
                now: t0.addingTimeInterval(0.6)
            ) == .busyWithOtherDownload,
            "deduplicator: different file while active reports busy"
        )

        let t1 = t0.addingTimeInterval(1)
        deduplicator.markReleased(url: fileURL, suggestedFilename: "file.bin", now: t1)
        check(
            deduplicator.shouldAccept(
                url: fileURL,
                suggestedFilename: "file.bin",
                now: t1.addingTimeInterval(2.5)
            ) == .accept,
            "deduplicator: accepted again after release + debounce window"
        )

        // MARK: - History source sanitisation

        let sharePage = URL(string: "https://example.test/share/page")
        let signedDirect = URL(string: "https://cdn.example.test/file.bin?token=secret")
        let preserved = BrowserSessionManager.sanitizeHistorySourcePage(
            sharePage,
            directURL: signedDirect,
            fallbackAddress: "https://example.test/share/page"
        )
        check(
            preserved == "https://example.test/share/page",
            "history source: share page is preserved over a signed direct URL"
        )
        check(
            preserved?.contains("token=secret") != true,
            "history source: signed token never leaks from the direct URL"
        )

        let dropboxSource = "https://www.dropbox.com/scl/fi/x/y?rlkey=dropbox-key&dl=1&token=secret"
        let dropboxSafe = BrowserSessionManager.sanitizeHistorySourcePage(
            URL(string: dropboxSource),
            directURL: signedDirect,
            fallbackAddress: dropboxSource
        )
        check(
            dropboxSafe == "https://www.dropbox.com/scl/fi/x/y?rlkey=dropbox-key",
            "history source: Dropbox rlkey is kept and dl/token are stripped"
        )
        check(
            dropboxSafe?.contains("rlkey=dropbox-key") == true,
            "history source: Dropbox rlkey is preserved"
        )
        check(
            dropboxSafe?.contains("token=secret") != true,
            "history source: Dropbox sanitisation never leaks token=secret"
        )
    }
}
