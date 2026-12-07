import CryptoKit
import Foundation

@main
struct VerifyHTTP {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(
            timeout: TimeInterval = 60,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        // MARK: - SSRF policy

        check(
            (try? HTTPURLPolicy.normalizedURL(from: "https://user:pass@example.com/file")) == nil,
            "URL с логином и паролем отклоняется"
        )
        check(
            (try? HTTPURLPolicy.normalizedURL(from: "file:///etc/passwd")) == nil,
            "file:// запрещён"
        )
        check(
            (try? HTTPURLPolicy.normalizedURL(from: "ftp://example.com/file")) == nil,
            "ftp:// запрещён"
        )
        check(
            HTTPURLPolicy.isForbiddenIPAddress("127.0.0.1"),
            "loopback IPv4 запрещён"
        )
        check(
            HTTPURLPolicy.isForbiddenIPAddress("10.10.10.10"),
            "private IPv4 запрещён"
        )
        check(
            HTTPURLPolicy.isForbiddenIPAddress("169.254.169.254"),
            "metadata IPv4 запрещён"
        )
        check(
            HTTPURLPolicy.isForbiddenIPAddress("::1"),
            "loopback IPv6 запрещён"
        )
        check(
            HTTPURLPolicy.isForbiddenIPAddress("fe80::1"),
            "link-local IPv6 запрещён"
        )
        check(
            !HTTPURLPolicy.isForbiddenIPAddress("8.8.8.8"),
            "публичный IPv4 разрешён"
        )
        check(
            (try? await HTTPURLPolicy.validateForRequest(URL(string: "http://127.0.0.1/")!)) == nil,
            "validateForRequest блокирует loopback"
        )
        check(
            (try? await HTTPURLPolicy.validateForRequest(URL(string: "http://localhost/")!)) == nil,
            "localhost блокируется"
        )
        check(
            (try? await HTTPURLPolicy.validateForRequest(URL(string: "http://169.254.169.254/latest/meta-data/")!)) == nil,
            "metadata endpoint блокируется"
        )

        // MARK: - Local test server

        let server: TestServer
        do {
            server = try TestServer()
        } catch {
            print("FAIL: локальный тестовый сервер не запустился: \(error.localizedDescription)")
            exit(1)
        }
        defer { server.stop() }

        let base = URL(string: "http://127.0.0.1:\(server.port)")!
        let resolver = HTTPResolver(allowLoopbackForTesting: true)

        // MARK: - HTTPResolver

        do {
            let client = HTTPProbeClient(allowLoopbackForTesting: false)
            _ = try await client.probe(URLRequest(url: base.appendingPathComponent("file")))
            check(false, "Транспорт анализа блокирует loopback без тестового режима")
        } catch is HTTPURLPolicyError {
            check(true, "Транспорт анализа блокирует loopback без тестового режима")
        } catch {
            check(false, "Блокировка loopback дала неожиданную ошибку: \(error.localizedDescription)")
        }

        do {
            let client = HTTPProbeClient(allowLoopbackForTesting: true)
            let url = base.appendingPathComponent("no-range")
            let metadata = try await client.probe(URLRequest(url: url))
            check(metadata.statusCode == 200, "Ограниченный GET читает заголовки большого ответа")
            do {
                _ = try await client.fetch(url, maxBodyBytes: 1)
                check(false, "Загрузка HTML прерывается на лимите тела")
            } catch HTTPProbeError.bodyTooLarge {
                check(true, "Загрузка HTML прерывается на лимите тела")
            }
        } catch {
            check(false, "Проверка ограничения тела HTTP: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("file"))
            check(info.kind == .file, "прямая ссылка определяется как файл")
            check(info.name == "file", "имя берётся из URL")
            check(info.size == server.payloadSize, "Content-Length читается")
            check(info.acceptsRanges, "Accept-Ranges определяется")
            check(info.contentType == "application/octet-stream", "Content-Type определяется")
        } catch {
            check(false, "прямая ссылка: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("no-range"))
            check(info.kind == .file, "файл без Range определяется как файл")
            check(!info.acceptsRanges, "отсутствие Range фиксируется")
        } catch {
            check(false, "файл без Range: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("html"))
            check(info.kind == .webPage, "HTML-страница определяется как WebPage")
        } catch {
            check(false, "HTML-страница: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("head405"))
            check(info.kind == .file, "HEAD 405 обрабатывается через GET с Range")
            check(info.acceptsRanges, "Range fallback сообщает о поддержке докачки")
        } catch {
            check(false, "HEAD 405: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("attachment"))
            check(info.kind == .file, "Content-Disposition attachment считается файлом")
            check(info.name == "report.txt", "имя из Content-Disposition")
        } catch {
            check(false, "Content-Disposition: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("utf8"))
            check(info.name.contains("Пример файл"), "UTF-8 имя из filename* сохраняется")
            check(info.name.hasSuffix(".pdf"), "расширение UTF-8 имени сохраняется")
        } catch {
            check(false, "UTF-8 имя: \(error.localizedDescription)")
        }

        do {
            let info = try await resolver.analyze(base.appendingPathComponent("redirect2"))
            check(info.kind == .file, "цепочка редиректов обрабатывается")
        } catch {
            check(false, "редиректы: \(error.localizedDescription)")
        }

        do {
            _ = try await resolver.analyze(base.appendingPathComponent("private-redirect"))
            check(false, "редирект в private IP блокируется")
        } catch let error as HTTPURLPolicyError {
            if case .privateAddress = error {
                check(true, "редирект в private IP блокируется")
            } else {
                check(false, "редирект в private IP дал неожиданную ошибку: \(error)")
            }
        } catch {
            check(false, "редирект в private IP дал неожиданную ошибку: \(error)")
        }

        do {
            _ = try await resolver.analyze(base.appendingPathComponent("metadata-redirect"))
            check(false, "редирект в metadata endpoint блокируется")
        } catch let error as HTTPURLPolicyError {
            if case .privateAddress = error {
                check(true, "редирект в metadata endpoint блокируется")
            } else {
                check(false, "metadata redirect: \(error)")
            }
        } catch {
            check(false, "metadata redirect: \(error)")
        }

        do {
            let proxy = try await Aria2SafeProxy.start(allowLoopbackForTesting: true)
            defer { proxy.stop() }
            let result = try await ProcessRunner.shared.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: [
                    "--disable", "--silent", "--location", "--output", "/dev/null", "--max-time", "5",
                    "--noproxy", "", "--proxy", proxy.proxyURL,
                    "--write-out", "%{http_code} %{num_redirects}", "--",
                    base.appendingPathComponent("private-redirect").absoluteString
                ],
                timeout: 6
            )
            check(!result.timedOut && result.stdoutText == "502 1", "Прокси проверяет адрес после HTTP-редиректа")
        } catch {
            check(false, "Проверка редиректа через прокси: \(error.localizedDescription)")
        }

        do {
            _ = try await resolver.analyze(base.appendingPathComponent("expired"))
            check(false, "410 даёт понятную ошибку")
        } catch let error as HTTPResolverError {
            check(error == .notFound, "410 даёт понятную ошибку")
        } catch {
            check(false, "410 дал неожиданную ошибку: \(error)")
        }

        do {
            let resolved = try await resolver.resolve(base.appendingPathComponent("file"))
            check(resolved.resourceType == .file, "ResolvedLink для файла имеет тип file")
            check(resolved.providerID == .http, "ResolvedLink помечен HTTP-провайдером")
            check(resolved.availableActions.contains(.download), "для файла доступна загрузка")
        } catch {
            check(false, "ResolvedLink файла: \(error.localizedDescription)")
        }

        do {
            let resolved = try await resolver.resolve(base.appendingPathComponent("html"))
            check(resolved.resourceType == .webPage, "ResolvedLink для HTML имеет тип webPage")
            check(!resolved.availableActions.contains(.download), "для HTML нет действия download")
        } catch {
            check(false, "ResolvedLink HTML: \(error.localizedDescription)")
        }

        // MARK: - Universal link screen model

        let viewModelRegistry = ProviderRegistry(registerBuiltIns: false)
        viewModelRegistry.register(provider: ProviderRegistry.httpProvider, resolver: resolver)

        let httpViewModel = PublicLinkViewModel(registry: viewModelRegistry)
        httpViewModel.linkText = base.appendingPathComponent("file").absoluteString
        await httpViewModel.openLink()
        check(httpViewModel.isHTTPFile, "экран ссылки распознаёт HTTP-файл")
        check(httpViewModel.entries.count == 1, "экран ссылки показывает один файл")
        check(httpViewModel.transferSource == base.appendingPathComponent("file").absoluteString, "экран ссылки сохраняет исходный URL")

        let pageViewModel = PublicLinkViewModel(registry: viewModelRegistry)
        pageViewModel.linkText = base.appendingPathComponent("html").absoluteString
        await pageViewModel.openLink()
        check(pageViewModel.isWebPage, "экран ссылки распознаёт HTML")
        check(pageViewModel.entries.isEmpty, "HTML не превращается в файл")
        check(pageViewModel.resolvedLink?.availableActions.contains(.download) == false, "HTML не получает действие download")

        // MARK: - Provider registry

        let registry = ProviderRegistry()
        check(registry.provider(for: .http) != nil, "HTTP-провайдер зарегистрирован")
        check(registry.provider(for: .yandexDisk) != nil, "Яндекс-провайдер остаётся зарегистрированным")
        check(
            registry.resolver(for: URL(string: "https://disk.yandex.ru/d/abc")!)?.providerID == .yandexDisk,
            "Яндекс-resolver имеет приоритет для ссылок Диска"
        )
        check(
            registry.resolver(for: URL(string: "https://example.com/file.zip")!)?.providerID == .http,
            "HTTP-resolver выбирается для прямой ссылки"
        )

        // MARK: - BrowserDownloadResolver

        do {
            let browserResolver = BrowserDownloadResolver(httpResolver: resolver)
            let request = try await browserResolver.makeDownloadRequest(
                candidate: BrowserDownloadCandidate(
                    url: base.appendingPathComponent("file"),
                    suggestedFilename: "browser-name.bin",
                    userInitiated: true
                ),
                destinationDirectory: FileManager.default.temporaryDirectory,
                allowOverwrite: false
            )
            check(request.engineID == .aria2, "браузерный resolver выбирает aria2")
            check(request.providerID == .http, "браузерный resolver сохраняет HTTP-провайдера")
            check(request.name == "browser-name.bin", "браузерный resolver учитывает имя из WebView")
        } catch {
            check(false, "BrowserDownloadResolver: \(error.localizedDescription)")
        }

        do {
            let browserResolver = BrowserDownloadResolver(httpResolver: resolver)
            _ = try await browserResolver.makeDownloadRequest(
                candidate: BrowserDownloadCandidate(
                    url: base.appendingPathComponent("html"),
                    suggestedFilename: nil,
                    userInitiated: true
                ),
                destinationDirectory: FileManager.default.temporaryDirectory,
                allowOverwrite: false
            )
            check(false, "браузерный resolver отклоняет HTML")
        } catch {
            check(true, "браузерный resolver отклоняет HTML")
        }

        // MARK: - aria2 engine

        guard let aria2URL = Aria2Locator.currentExecutableURL() else {
            print("FAIL: aria2c не найден")
            exit(1)
        }
        print("aria2: \(aria2URL.path)")

        let engine = Aria2DownloadEngine(
            resolver: resolver,
            locatorExecutable: { aria2URL },
            allowLoopbackForTesting: true
        )
        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-stage5-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)

        // Direct file with progress.
        let progress = ProgressCollector()
        let directDestination = testRoot.appendingPathComponent("file.bin")
        let directJob = makeJob(
            url: base.appendingPathComponent("file"),
            name: "file.bin",
            destination: directDestination,
            size: server.payloadSize
        )
        do {
            try await engine.download(job: directJob) { snapshot in
                progress.append(snapshot)
            }
            check(fileSize(directDestination) == server.payloadSize, "aria2 скачал файл целиком")
            check(sha256(directDestination) == server.payloadSHA256, "SHA-256 файла совпадает")
            check(progress.maxBytes > 0, "aria2 сообщает прогресс")
        } catch {
            check(false, "aria2 прямое скачивание: \(error.localizedDescription)")
        }

        // File without Range.
        let noRangeDestination = testRoot.appendingPathComponent("no-range.bin")
        let noRangeJob = makeJob(
            url: base.appendingPathComponent("no-range"),
            name: "no-range.bin",
            destination: noRangeDestination,
            size: server.payloadSize
        )
        do {
            try await engine.download(job: noRangeJob) { _ in }
            check(fileSize(noRangeDestination) == server.payloadSize, "файл без Range скачан")
        } catch {
            check(false, "файл без Range: \(error.localizedDescription)")
        }

        // Slow download with progress and cancellation.
        let cancelDestination = testRoot.appendingPathComponent("slow.bin")
        let cancelJob = makeJob(
            url: base.appendingPathComponent("slow-range"),
            name: "slow.bin",
            destination: cancelDestination,
            size: server.payloadSize
        )
        let cancelTask = Task {
            try await engine.download(job: cancelJob) { _ in }
        }
        let cancelStateURL = URL(fileURLWithPath: cancelDestination.path + ".aria2")
        let partialObserved = await waitUntil(timeout: 20) {
            fileSize(cancelDestination) > 100_000
                && FileManager.default.fileExists(atPath: cancelStateURL.path)
        }
        check(partialObserved, "aria2 начал медленную загрузку и создал состояние")
        cancelTask.cancel()
        do {
            try await cancelTask.value
            check(false, "отмена aria2 завершается CancellationError")
        } catch is CancellationError {
            check(true, "отмена aria2 завершается CancellationError")
        } catch {
            check(false, "отмена aria2 дала неожиданную ошибку: \(error)")
        }
        check(fileSize(cancelDestination) > 0, "частичный файл сохранён после отмены")
        check(
            FileManager.default.fileExists(atPath: cancelDestination.path + ".aria2"),
            "состояние .aria2 сохранено после отмены"
        )

        // Resume using the same URL and sidecar.
        let resumeJob = makeJob(
            url: base.appendingPathComponent("slow-range"),
            name: "slow.bin",
            destination: cancelDestination,
            size: server.payloadSize,
            allowOverwrite: true
        )
        do {
            try await engine.download(job: resumeJob) { _ in }
            check(fileSize(cancelDestination) == server.payloadSize, "докачка завершила файл")
            check(sha256(cancelDestination) == server.payloadSHA256, "докачанный файл совпадает по SHA-256")
        } catch {
            check(false, "докачка: \(error.localizedDescription)")
        }

        // Conflict protection.
        let conflictDestination = testRoot.appendingPathComponent("conflict.bin")
        try? Data("existing".utf8).write(to: conflictDestination)
        let conflictJob = makeJob(
            url: base.appendingPathComponent("file"),
            name: "conflict.bin",
            destination: conflictDestination,
            size: server.payloadSize,
            allowOverwrite: false
        )
        do {
            try await engine.download(job: conflictJob) { _ in }
            check(false, "существующий файл не перезаписывается")
        } catch {
            check(
                (try? String(contentsOf: conflictDestination, encoding: .utf8)) == "existing",
                "конфликтный файл остался нетронутым"
            )
        }

        // Connection drop and aria2 retry.
        let dropDestination = testRoot.appendingPathComponent("drop.bin")
        let dropJob = makeJob(
            url: base.appendingPathComponent("drop-once"),
            name: "drop.bin",
            destination: dropDestination,
            size: server.payloadSize
        )
        do {
            try await engine.download(job: dropJob) { _ in }
            check(fileSize(dropDestination) == server.payloadSize, "обрыв соединения не ломает загрузку")
        } catch {
            check(false, "обрыв соединения: \(error.localizedDescription)")
        }

        // MARK: - DownloadManager queue and history

        let historyURL = testRoot.appendingPathComponent("http-history.json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            aria2Engine: engine,
            serviceProvider: { _ in throw Aria2EngineError.notInstalled }
        )
        let firstDestination = testRoot.appendingPathComponent("queue-1.bin")
        let secondDestination = testRoot.appendingPathComponent("queue-2.bin")
        let queueRequests = [
            DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: base.appendingPathComponent("file").absoluteString,
                name: "queue-1.bin",
                isDirectory: false,
                expectedSize: server.payloadSize,
                destinationURL: firstDestination,
                allowOverwrite: false,
                metadata: ["domain": "127.0.0.1", "acceptRanges": "true"]
            ),
            DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: base.appendingPathComponent("attachment").absoluteString,
                name: "queue-2.bin",
                isDirectory: false,
                expectedSize: 19,
                destinationURL: secondDestination,
                allowOverwrite: false,
                metadata: ["domain": "127.0.0.1", "acceptRanges": "false"]
            )
        ]
        let queueIDs = manager.enqueue(queueRequests)
        let queueDone = await waitUntil(timeout: 90) {
            manager.jobs.filter { queueIDs.contains($0.id) }.allSatisfy { $0.status.isTerminal }
        }
        check(queueDone, "HTTP-очередь завершилась")
        check(
            manager.jobs.filter { queueIDs.contains($0.id) }.allSatisfy { $0.status == .completed },
            "оба HTTP-задания completed"
        )
        check(manager.jobs.filter { queueIDs.contains($0.id) }.allSatisfy { $0.engineID == .aria2 }, "история заданий использует aria2")
        check(manager.jobs.first { $0.id == queueIDs[0] }?.metadata["domain"] == "127.0.0.1", "метаданные сохраняются в задании")
        if let loaded = DownloadHistoryStore(fileURL: historyURL).load().first(where: { $0.id == queueIDs[0] }) {
            check(loaded.engineID == .aria2, "история сохраняет aria2")
            check(loaded.metadata["domain"] == "127.0.0.1", "история сохраняет safe metadata")
            check(loaded.sourcePath.hasPrefix("http://127.0.0.1:"), "история сохраняет исходный URL")
        } else {
            check(false, "история загружает HTTP-задание")
        }

        // Retry from DownloadManager: conflict first, then explicit retry.
        let retryDestination = testRoot.appendingPathComponent("retry.bin")
        try? Data("old content".utf8).write(to: retryDestination)
        let retryRequest = DownloadRequest(
            accountID: "http",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: base.appendingPathComponent("file").absoluteString,
            name: "retry.bin",
            isDirectory: false,
            expectedSize: server.payloadSize,
            destinationURL: retryDestination,
            allowOverwrite: false
        )
        let failedID = manager.enqueue([retryRequest]).first
        let failedDone = await waitUntil(timeout: 30) {
            manager.jobs.first { $0.id == failedID }?.status.isTerminal == true
        }
        check(failedDone && manager.jobs.first { $0.id == failedID }?.status == .failed, "конфликт HTTP-файла фиксируется в очереди")
        if let failedID, let retriedID = manager.retry(jobID: failedID) {
            let retriedDone = await waitUntil(timeout: 60) {
                manager.jobs.first { $0.id == retriedID }?.status.isTerminal == true
            }
            check(
                retriedDone && manager.jobs.first { $0.id == retriedID }?.status == .completed,
                "повтор HTTP-задания через DownloadManager завершается"
            )
            check(fileSize(retryDestination) == server.payloadSize, "повтор заменяет конфликтный файл")
        } else {
            check(false, "повтор HTTP-задания создаёт новое выполнение")
        }

        // MARK: - Aria2 integrity & edge-case regressions

        // 1. Orphaned hidden .aria2 when destination file is missing
        let orphanDestination = testRoot.appendingPathComponent("orphan.bin")
        let orphanStateURL = URL(fileURLWithPath: orphanDestination.path + ".aria2")
        let orphanJob = makeJob(
            url: base.appendingPathComponent("slow-range"),
            name: "orphan.bin",
            destination: orphanDestination,
            size: server.payloadSize
        )
        let orphanTask = Task {
            try await engine.download(job: orphanJob) { _ in }
        }
        let orphanStarted = await waitUntil(timeout: 20) {
            fileSize(orphanDestination) > 100_000
                && FileManager.default.fileExists(atPath: orphanStateURL.path)
        }
        check(orphanStarted, "orphan тест: начата загрузка и создан .aria2")
        orphanTask.cancel()
        _ = try? await orphanTask.value
        try? FileManager.default.removeItem(at: orphanDestination)
        check(
            !FileManager.default.fileExists(atPath: orphanDestination.path)
                && FileManager.default.fileExists(atPath: orphanStateURL.path),
            "orphan тест: файл удалён вручную, скрытый .aria2 остался"
        )
        let orphanRestartJob = makeJob(
            url: base.appendingPathComponent("slow-range"),
            name: "orphan.bin",
            destination: orphanDestination,
            size: server.payloadSize,
            allowOverwrite: false
        )
        do {
            try await engine.download(job: orphanRestartJob) { _ in }
            check(fileSize(orphanDestination) == server.payloadSize, "orphan .aria2 очищен и файл скачан с нуля")
            check(sha256(orphanDestination) == server.payloadSHA256, "orphan файл без нулевых дыр (SHA-256 совпадает)")
        } catch {
            check(false, "orphan перезапуск: \(error.localizedDescription)")
        }

        // 2. Extra server tests: Range disappears + unknown-size ZIP + prepareForTermination
        if let extraServer = try? ExtraAria2TestServer() {
            defer { extraServer.stop() }
            let extraBase = URL(string: "http://127.0.0.1:\(extraServer.port)")!

            // 2a. Server stops supporting Range between pause and resume
            let toggleDest = testRoot.appendingPathComponent("toggle-range.bin")
            let toggleStateURL = URL(fileURLWithPath: toggleDest.path + ".aria2")
            let toggleJob = makeJob(
                url: extraBase.appendingPathComponent("toggle-range"),
                name: "toggle-range.bin",
                destination: toggleDest,
                size: extraServer.payloadSize
            )
            let toggleTask = Task {
                try await engine.download(job: toggleJob) { _ in }
            }
            let toggleStarted = await waitUntil(timeout: 20) {
                fileSize(toggleDest) > 65_536
                    && FileManager.default.fileExists(atPath: toggleStateURL.path)
            }
            check(toggleStarted, "toggle-range тест: начата загрузка с Range")
            toggleTask.cancel()
            _ = try? await toggleTask.value

            // Flip server to no-range mode
            _ = try? await URLSession.shared.data(from: extraBase.appendingPathComponent("control-disable-range"))

            let noOverwriteResume = makeJob(
                url: extraBase.appendingPathComponent("toggle-range"),
                name: "toggle-range.bin",
                destination: toggleDest,
                size: extraServer.payloadSize,
                allowOverwrite: false
            )
            do {
                try await engine.download(job: noOverwriteResume) { _ in }
                check(false, "без allowOverwrite при потере Range возвращается resumeUnavailable")
            } catch let error as Aria2EngineError {
                check(error == .resumeUnavailable, "без allowOverwrite при потере Range ошибка == resumeUnavailable")
            } catch {
                check(false, "неожиданная ошибка потери Range: \(error)")
            }

            let overwriteResume = makeJob(
                url: extraBase.appendingPathComponent("toggle-range"),
                name: "toggle-range.bin",
                destination: toggleDest,
                size: extraServer.payloadSize,
                allowOverwrite: true
            )
            do {
                try await engine.download(job: overwriteResume) { _ in }
                check(fileSize(toggleDest) == extraServer.payloadSize, "при allowOverwrite и потере Range файл перезапущен с байта 0")
                check(sha256(toggleDest) == extraServer.payloadSHA256, "перезапущенный файл при потере Range совпадает по SHA-256")
            } catch {
                check(false, "перезапуск при потере Range: \(error.localizedDescription)")
            }

            // 2b. Truncated unknown-size ZIP without EOCD MUST be rejected
            let truncZipDest = testRoot.appendingPathComponent("truncated-folder.zip")
            let truncZipJob = DownloadJob(
                accountID: "http",
                remoteName: "",
                providerID: .dropbox,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: extraBase.appendingPathComponent("chunked-truncated-zip").absoluteString,
                name: "truncated-folder.zip",
                isDirectory: false,
                destinationURL: truncZipDest,
                expectedSize: nil,
                allowOverwrite: false,
                metadata: ["domain": "127.0.0.1", "folderZip": "true"]
            )
            do {
                try await engine.download(job: truncZipJob) { _ in }
                check(false, "усечённый chunked ZIP без EOCD отклоняется")
            } catch {
                check(true, "усечённый chunked ZIP без EOCD не помечается completed")
            }

            // Valid unknown-size chunked ZIP with EOCD succeeds
            let validZipDest = testRoot.appendingPathComponent("valid-folder.zip")
            let validZipJob = DownloadJob(
                accountID: "http",
                remoteName: "",
                providerID: .dropbox,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: extraBase.appendingPathComponent("chunked-valid-zip").absoluteString,
                name: "valid-folder.zip",
                isDirectory: false,
                destinationURL: validZipDest,
                expectedSize: nil,
                allowOverwrite: false,
                metadata: ["domain": "127.0.0.1", "folderZip": "true"]
            )
            do {
                try await engine.download(job: validZipJob) { _ in }
                check(fileSize(validZipDest) > 22, "валидный chunked ZIP с EOCD завершается успешно")
            } catch {
                check(false, "валидный chunked ZIP с EOCD упал: \(error.localizedDescription)")
            }

            // 0-byte chunked stream without Content-Length rejected
            let emptyChunkedDest = testRoot.appendingPathComponent("empty-chunked.bin")
            let emptyChunkedJob = makeJob(
                url: extraBase.appendingPathComponent("chunked-empty"),
                name: "empty-chunked.bin",
                destination: emptyChunkedDest,
                size: nil
            )
            do {
                try await engine.download(job: emptyChunkedJob) { _ in }
                check(false, "пустой chunked поток (0 байт) отклоняется")
            } catch {
                check(true, "пустой chunked поток (0 байт) не помечается completed")
            }

            // 2c. prepareForTermination cleanly shuts down active aria2 RPC
            let termDest = testRoot.appendingPathComponent("term-slow.bin")
            let termStateURL = URL(fileURLWithPath: termDest.path + ".aria2")
            let termJob = makeJob(
                url: base.appendingPathComponent("slow-range"),
                name: "term-slow.bin",
                destination: termDest,
                size: server.payloadSize
            )
            let termTask = Task {
                try await engine.download(job: termJob) { _ in }
            }
            let termStarted = await waitUntil(timeout: 20) {
                fileSize(termDest) > 65_536
                    && FileManager.default.fileExists(atPath: termStateURL.path)
            }
            check(termStarted, "prepareForTermination: медленная загрузка активна")
            await engine.prepareForTermination()
            termTask.cancel()
            _ = try? await termTask.value
            check(FileManager.default.fileExists(atPath: termStateURL.path), "prepareForTermination: .aria2 сохранён после штатного завершения")
        } else {
            check(false, "ExtraAria2TestServer не запустился")
        }

        print("Временный каталог теста: \(testRoot.path)")
        print(failures == 0 ? "ИТОГ: все проверки пройдены" : "ИТОГ: ошибок — \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor
    private static func makeJob(
        url: URL,
        name: String,
        destination: URL,
        size: Int64?,
        allowOverwrite: Bool = false
    ) -> DownloadJob {
        DownloadJob(
            accountID: "http",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: url.absoluteString,
            name: name,
            isDirectory: false,
            destinationURL: destination,
            expectedSize: size,
            allowOverwrite: allowOverwrite,
            metadata: ["domain": url.host ?? ""]
        )
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func sha256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [Int64] = []

    var maxBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return bytes.max() ?? 0
    }

    func append(_ snapshot: DownloadEngineProgress) {
        lock.lock()
        bytes.append(snapshot.bytes)
        lock.unlock()
    }
}

private final class TestServer {
    let port: Int
    let payloadSize: Int64
    let payloadSHA256: String
    private let process: Process

    init() throws {
        let scriptURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tools/http_test_server.py")
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["PYTHONUNBUFFERED": "1"]
        ) { _, new in new }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        let portLine = Self.readLine(stdout.fileHandleForReading)
        let hashLine = Self.readLine(stdout.fileHandleForReading)
        guard portLine.hasPrefix("PORT="),
              let parsedPort = Int(portLine.dropFirst("PORT=".count)),
              hashLine.hasPrefix("SHA256=") else {
            let errorData = stderr.fileHandleForReading.availableData
            let errorText = String(decoding: errorData, as: UTF8.self)
            process.terminate()
            throw NSError(
                domain: "VerifyHTTP",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "bad server output: \(errorText)"]
            )
        }

        port = parsedPort
        payloadSHA256 = String(hashLine.dropFirst("SHA256=".count))
        payloadSize = Int64(4 * 1024 * 1024)
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        // python3 на macOS может запускать Python.app отдельным процессом.
        for _ in 0..<2 {
            let killer = Process()
            killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killer.arguments = ["-9", "-f", "[h]ttp_test_server.py"]
            killer.standardOutput = FileHandle.nullDevice
            killer.standardError = FileHandle.nullDevice
            try? killer.run()
            killer.waitUntilExit()
            usleep(200_000)
        }
    }

    private static func readLine(_ handle: FileHandle) -> String {
        var data = Data()
        while true {
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else {
                break
            }
            if byte.first == 0x0A { break }
            data.append(byte)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class ExtraAria2TestServer {
    let port: Int
    let payloadSize: Int64
    let payloadSHA256: String
    private let process: Process
    private let scriptURL: URL

    init() throws {
        let serverCode = """
        import hashlib, io, sys, threading, time, zipfile
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from urllib.parse import urlparse

        PAYLOAD = bytes((i * 11 + 5) & 0xFF for i in range(2 * 1024 * 1024))
        LOCK = threading.Lock()
        STATE = {"range_enabled": True}

        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.comment = b"DownDone-Archive-Comment"
            zf.writestr("hello.txt", b"hello world\\n" * 64)
        VALID_ZIP = buf.getvalue()
        TRUNCATED_ZIP = VALID_ZIP[:-25]

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, fmt, *args): pass
            def do_HEAD(self): self.route(head=True)
            def do_GET(self): self.route(head=False)
            def route(self, head):
                path = urlparse(self.path).path
                if path == "/control-disable-range":
                    with LOCK:
                        STATE["range_enabled"] = False
                    self.send_response(200)
                    self.send_header("Content-Length", "2")
                    self.end_headers()
                    if not head: self.wfile.write(b"ok")
                elif path == "/toggle-range":
                    with LOCK:
                        range_enabled = STATE["range_enabled"]
                    total = len(PAYLOAD)
                    start, end, status = 0, total - 1, 200
                    rh = self.headers.get("Range") if range_enabled else None
                    if rh and rh.startswith("bytes="):
                        spec = rh[6:].split(",", 1)[0].strip()
                        left, right = spec.split("-", 1)
                        if left: start = int(left)
                        if right: end = min(int(right), total - 1)
                        if start < total: status = 206
                    body = PAYLOAD[start:end + 1]
                    self.send_response(status)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(body)))
                    if range_enabled:
                        self.send_header("Accept-Ranges", "bytes")
                    if status == 206:
                        self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                    self.end_headers()
                    if head: return
                    try:
                        for offset in range(0, len(body), 65536):
                            self.wfile.write(body[offset:offset + 65536])
                            self.wfile.flush()
                            if range_enabled:
                                time.sleep(0.15)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
                elif path == "/chunked-truncated-zip":
                    self.send_chunked(head, TRUNCATED_ZIP, "application/zip")
                elif path == "/chunked-valid-zip":
                    self.send_chunked(head, VALID_ZIP, "application/zip")
                elif path == "/chunked-empty":
                    self.send_chunked(head, b"", "application/octet-stream")
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            def send_chunked(self, head, data, content_type):
                self.send_response(200)
                self.send_header("Content-Type", content_type)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                if head:
                    return
                if data:
                    self.wfile.write(f"{len(data):x}\\r\\n".encode() + data + b"\\r\\n")
                self.wfile.write(b"0\\r\\n\\r\\n")
                self.wfile.flush()

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        print(f"PORT={server.server_address[1]}", flush=True)
        print(f"SHA256={hashlib.sha256(PAYLOAD).hexdigest()}", flush=True)
        server.serve_forever()
        """

        scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-extra-http-server-\(UUID().uuidString).py")
        try Data(serverCode.utf8).write(to: scriptURL)

        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["PYTHONUNBUFFERED": "1"]
        ) { _, new in new }

        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()

        let portLine = Self.readLine(stdout.fileHandleForReading)
        let hashLine = Self.readLine(stdout.fileHandleForReading)
        guard portLine.hasPrefix("PORT="),
              let parsedPort = Int(portLine.dropFirst("PORT=".count)),
              hashLine.hasPrefix("SHA256=") else {
            process.terminate()
            try? FileManager.default.removeItem(at: scriptURL)
            throw NSError(domain: "VerifyHTTP", code: 2)
        }
        port = parsedPort
        payloadSHA256 = String(hashLine.dropFirst("SHA256=".count))
        payloadSize = Int64(2 * 1024 * 1024)
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: scriptURL)
    }

    private static func readLine(_ handle: FileHandle) -> String {
        var data = Data()
        while true {
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else { break }
            if byte.first == 0x0A { break }
            data.append(byte)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
