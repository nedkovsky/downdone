import Foundation

@main
struct VerifyBrowser {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-browser-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // MARK: - Transient URL never goes to history

        let historyURL = root.appendingPathComponent("history.json")
        let transient = URL(string: "https://cdn.example.test/signed/file.bin?token=secret")!
        let sourcePage = URL(string: "https://example.test/page")!
        var job = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "file.bin",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("file.bin"),
            expectedSize: 10,
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "sourcePage": sourcePage.absoluteString],
            transientSourceURL: transient
        )
        job.status = .completed
        do {
            try DownloadHistoryStore(fileURL: historyURL).save([job])
            let loaded = DownloadHistoryStore(fileURL: historyURL).load().first
            check(loaded?.transientSourceURL == nil, "transient URL не сохраняется в истории")
            check(loaded?.sourcePath == sourcePage.absoluteString, "история хранит исходную страницу")
            let text = String(decoding: (try? Data(contentsOf: historyURL)) ?? Data(), as: UTF8.self)
            check(!text.contains("token=secret"), "секрет из transient URL отсутствует в JSON")
        } catch {
            check(false, "история transient URL: \(error.localizedDescription)")
        }

        // MARK: - Source privacy across capture, persistence and legacy reload
        let signedPage = "https://unknown.example.test/share?id=123&token=pageMarker"
        let signedAddress = "https://unknown.example.test/file?signature=addressMarker"
        let direct = URL(string: "https://cdn.example.test/file?token=directMarker")!
        check(BrowserSessionManager.sanitizeHistorySourcePage(
            URL(string: signedPage), directURL: direct, fallbackAddress: signedAddress
        ) == nil, "unknown signed pages and fallback addresses stay transient")

        let dropbox = "https://www.dropbox.com/scl/fi/x/y?rlkey=publicKey"
        let providerPage = dropbox + "&dl=1&token=providerMarker#fragmentMarker"
        check(BrowserSessionManager.sanitizeHistorySourcePage(
            URL(string: providerPage), directURL: direct, fallbackAddress: signedAddress
        ) == dropbox, "recognized public page keeps only supported parameters")

        for engine in [DownloadEngineKind.aria2, .webkit] {
            let store = DownloadHistoryStore(fileURL: root.appendingPathComponent("browser-privacy.json"))
            func browserJob(_ page: String) -> DownloadJob {
                var item = DownloadJob(
                    accountID: "browser", remoteName: "", providerID: engine == .webkit ? .browser : .http,
                    engineID: engine, resourceType: .file, sourcePath: signedAddress,
                    name: "test.bin", isDirectory: false, destinationURL: root.appendingPathComponent("test.bin"),
                    expectedSize: 1, allowOverwrite: false,
                    metadata: ["browserDownload": "true", "sourcePage": page],
                    transientSourceURL: direct
                )
                item.status = .completed
                return item
            }
            do {
                try store.save([browserJob(signedPage), browserJob(providerPage)])
                let bytes = try Data(contentsOf: store.fileURL)
                let json = String(decoding: bytes, as: UTF8.self)
                for marker in ["addressMarker", "pageMarker", "directMarker", "providerMarker", "fragmentMarker"] {
                    check(!json.contains(marker), "\(engine): JSON excludes \(marker)")
                }
                let loaded = store.load()
                check(loaded.count == 2, "\(engine): both history records restored")
                guard loaded.count == 2 else { continue }
                check(loaded[0].metadata["sourcePage"] == nil && loaded[0].historySource == nil,
                      "\(engine): unknown signed page cannot be reopened")
                check(loaded[1].historySource == .website(URL(string: dropbox)!),
                      "\(engine): safe provider page opens after restart")
                var legacy = try JSONSerialization.jsonObject(with: bytes) as! [[String: Any]]
                legacy[0]["sourcePath"] = signedAddress
                legacy[0]["metadata"] = ["browserDownload": "true", "sourcePage": signedPage,
                                         "browserStaticDirectURL": "true"]
                try JSONSerialization.data(withJSONObject: legacy).write(to: store.fileURL)
                let restored = store.load().first
                check(restored?.sourcePath.contains("addressMarker") == false &&
                      restored?.metadata["sourcePage"] == nil && restored?.metadata["browserStaticDirectURL"] == nil,
                      "\(engine): old signed addresses are filtered on read and cannot be retried as static")
            } catch {
                check(false, "\(engine): browser history privacy: \(error)")
            }
        }

        // MARK: - Retry policy for WebKit

        var webkitJob = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "session.bin",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("session.bin"),
            expectedSize: 10,
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "webkitDownloadID": UUID().uuidString]
        )
        webkitJob.status = .failed
        check(!webkitJob.isRetryable, "WebKit-задание не предлагает автоматический повтор")

        var browserAria2 = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "browser-aria2.bin",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("browser-aria2.bin"),
            expectedSize: 10,
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "sourcePage": sourcePage.absoluteString]
        )
        browserAria2.status = .failed
        check(!browserAria2.isRetryable, "браузерный aria2 без transient URL не повторяется после перезапуска")
        let browserAria2WithTransient = job
        check(browserAria2WithTransient.transientSourceURL != nil, "transient URL остаётся в памяти текущего задания")

        // Static browser-handoff URL policy & WebKit integrity checks
        check(
            BrowserSessionManager.isStaticPublicDirectURL(URL(string: "https://example.com/archive.zip")!),
            "статический HTTPS URL без query/fragment разрешён для persistence"
        )
        check(
            !BrowserSessionManager.isStaticPublicDirectURL(URL(string: "https://example.com/file.bin?token=secret")!),
            "URL с query-параметрами не считается статическим"
        )
        check(
            !BrowserSessionManager.isStaticPublicDirectURL(URL(string: "https://example.com/file.bin#part")!),
            "URL с fragment не считается статическим"
        )
        check(
            !BrowserSessionManager.isStaticPublicDirectURL(URL(string: "https://user:pass@example.com/file.bin")!),
            "URL с user/password не считается статическим"
        )

        var staticBrowserAria2 = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: "https://example.com/archive.zip",
            name: "archive.zip",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("archive.zip"),
            expectedSize: 1024,
            allowOverwrite: false,
            metadata: [
                "browserDownload": "true",
                "browserStaticDirectURL": "true",
                "sourcePage": sourcePage.absoluteString
            ]
        )
        staticBrowserAria2.status = .failed
        check(staticBrowserAria2.isRetryable, "статический браузерный aria2 повторяется после перезапуска")

        do {
            try BrowserSessionManager.validateCompletedWebKitDownload(
                actualSize: 0,
                pendingSize: nil,
                expectedSize: nil,
                progressTotalUnitCount: 0
            )
            check(false, "WebKit отклоняет пустой 0-байтный файл без expectedSize")
        } catch {
            check(true, "WebKit отклоняет пустой 0-байтный файл при unknown size")
        }

        do {
            try BrowserSessionManager.validateCompletedWebKitDownload(
                actualSize: 512,
                pendingSize: nil,
                expectedSize: nil,
                progressTotalUnitCount: 1024
            )
            check(false, "WebKit использует progress.totalUnitCount как fallback для проверки размера")
        } catch let error as WebKitDownloadError {
            check(error == .sizeMismatch(expected: 1024, actual: 512), "WebKit проверяет размер по progress.totalUnitCount")
        } catch {
            check(false, "WebKit fallback неожиданная ошибка: \(error)")
        }

        do {
            try BrowserSessionManager.validateCompletedWebKitDownload(
                actualSize: 512,
                pendingSize: nil,
                expectedSize: nil,
                progressTotalUnitCount: -1
            )
            check(true, "WebKit принимает непустой файл с unknown size")
        } catch {
            check(false, "WebKit непустой unknown size упал: \(error)")
        }

        // MARK: - WebKitDownloadEngine + DownloadManager

        let fake = FakeCoordinator()
        let engine = WebKitDownloadEngine(coordinator: fake)
        let managerHistoryURL = root.appendingPathComponent("manager-history.json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: managerHistoryURL),
            webKitEngine: engine,
            serviceProvider: { _ in throw Aria2EngineError.notInstalled }
        )

        let destination = root.appendingPathComponent("browser-download.bin")
        let request = DownloadRequest(
            accountID: "browser",
            remoteName: "",
            publicKey: nil,
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "browser-download.bin",
            isDirectory: false,
            expectedSize: 100,
            destinationURL: destination,
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "webkitDownloadID": "download-1"]
        )
        let id = manager.enqueue([request]).first
        let done = await waitUntil {
            manager.jobs.first { $0.id == id }?.status.isTerminal == true
        }
        check(done, "WebKit-задание завершилось через DownloadManager")
        check(manager.jobs.first { $0.id == id }?.status == .completed, "WebKit-задание completed")
        check(manager.jobs.first { $0.id == id }?.engineID == .webkit, "задание сохраняет WebKit-движок")
        check(fake.ranIDs.contains("download-1"), "WebKitDownloadEngine передал управление координатору")
        check(fake.lastProgressBytes == 100, "WebKit-прогресс передан в DownloadManager")

        if let loaded = DownloadHistoryStore(fileURL: managerHistoryURL).load().first(where: { $0.id == id }) {
            check(loaded.engineID == .webkit, "история сохраняет WebKit")
            check(loaded.metadata["browserDownload"] == "true", "история сохраняет browser metadata")
            check(loaded.transientSourceURL == nil, "история WebKit не содержит transient URL")
        } else {
            check(false, "история WebKit загружается")
        }

        // Failure and retry policy through manager.
        fake.shouldFail = true
        let failureRequest = DownloadRequest(
            accountID: "browser",
            remoteName: "",
            publicKey: nil,
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "failed.bin",
            isDirectory: false,
            expectedSize: 10,
            destinationURL: root.appendingPathComponent("failed.bin"),
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "webkitDownloadID": "download-2"]
        )
        let failureID = manager.enqueue([failureRequest]).first
        let failureDone = await waitUntil {
            manager.jobs.first { $0.id == failureID }?.status.isTerminal == true
        }
        check(failureDone && manager.jobs.first { $0.id == failureID }?.status == .failed, "ошибка WebKit сохраняется")
        if let failureID {
            check(manager.retry(jobID: failureID) == nil, "DownloadManager не повторяет WebKit-задание")
        }

        // Queued cancellation is routed to the coordinator.
        let queuedJob = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: sourcePage.absoluteString,
            name: "queued.bin",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("queued.bin"),
            expectedSize: nil,
            allowOverwrite: false,
            metadata: ["webkitDownloadID": "download-queued"]
        )
        await engine.cancelQueued(job: queuedJob)
        check(fake.cancelledIDs.contains("download-queued"), "отмена queued WebKit-задания доходит до координатора")

        print("Временный каталог теста: \(root.path)")
        print(failures == 0 ? "ИТОГ: все проверки пройдены" : "ИТОГ: ошибок — \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}

@MainActor
private final class FakeCoordinator: WebKitDownloadCoordinating {
    var shouldFail = false
    var ranIDs: [String] = []
    var cancelledIDs: [String] = []
    var lastProgressBytes: Int64?

    func runWebKitDownload(
        id: String,
        destination: URL,
        allowOverwrite: Bool,
        expectedSize: Int64?,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        ranIDs.append(id)
        if shouldFail {
            throw WebKitDownloadError.failed("test failure")
        }
        progress(DownloadEngineProgress(bytes: 50, totalBytes: 100))
        try await Task.sleep(nanoseconds: 100_000_000)
        progress(DownloadEngineProgress(bytes: 100, totalBytes: 100))
        lastProgressBytes = 100
    }

    func cancelQueuedWebKitDownload(id: String) {
        cancelledIDs.append(id)
    }
}
