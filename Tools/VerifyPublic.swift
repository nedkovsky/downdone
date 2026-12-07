import Foundation
import CryptoKit

@main
struct VerifyPublic {
    @MainActor
    static func main() async {
        var failures = 0
        let publicLink = "https://disk.yandex.ru/d/4Z0GsDwfR4gkPA"
        let filePath = "/Avia.pdf"
        let fileSize: Int64 = 1_729_622
        let fileSHA256 = "6e3c6721f21e0ff01a00c6fa13ace1e63be38bae58126e0bb4fdb459b6a4887c"

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(timeout: TimeInterval = 90, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        // MARK: - URL policy

        let normalized = try? PublicURLPolicy.normalizePublicLink(publicLink)
        check(normalized == publicLink, "публичная ссылка нормализуется")
        check((try? PublicURLPolicy.normalizePublicLink("http://disk.yandex.ru/d/abc")) == nil, "HTTP-ссылка отклоняется")
        check((try? PublicURLPolicy.normalizePublicLink("https://example.com/d/abc")) == nil, "сторонний домен отклоняется")
        check(PublicURLPolicy.isAllowedDownloadURL(URL(string: "https://mds.storage.yandex.net/file")!) , "CDN Яндекса разрешён")
        check(!PublicURLPolicy.isAllowedDownloadURL(URL(string: "http://mds.storage.yandex.net/file")!), "HTTP CDN отклоняется")
        check(!PublicURLPolicy.isAllowedDownloadURL(URL(string: "https://127.0.0.1/file")!), "локальный IP отклоняется")
        check(!PublicURLPolicy.isAllowedDownloadURL(URL(string: "https://evil.example/file")!), "посторонний домен скачивания отклоняется")

        let traversalName = PublicURLPolicy.safeLocalName("../../etc/passwd")
        check(!traversalName.contains("/") && traversalName != ".." && traversalName != ".", "path traversal в имени нейтрализуется")
        var used = Set<String>()
        let first = PublicURLPolicy.uniqueLocalName("File.txt", usedNames: &used)
        let second = PublicURLPolicy.uniqueLocalName("file.txt", usedNames: &used)
        check(first != second, "конфликт имён файлов устраняется")

        // MARK: - Public API

        let api = YandexPublicAPI()
        do {
            let root = try await api.resource(publicKey: publicLink, path: "/")
            print("Публичный ресурс: \(root.name), type=\(root.type), items=\(root.embedded?.items?.count ?? 0), total=\(root.embedded?.total ?? -1)")
            check(root.name == "Примеры", "публичная папка открывается без OAuth")
            check(root.isDirectory, "публичная ссылка определяется как папка")
            check(root.embedded?.total == 7, "API сообщает общее количество объектов")

            let firstPage = try await api.resource(publicKey: publicLink, path: "/", limit: 2, offset: 0)
            let secondPage = try await api.resource(publicKey: publicLink, path: "/", limit: 2, offset: 2)
            check(firstPage.embedded?.items?.count == 2, "пагинация: первая страница limit=2")
            check(secondPage.embedded?.items?.count == 2, "пагинация: вторая страница offset=2")
            check(firstPage.embedded?.items?.first?.name != secondPage.embedded?.items?.first?.name, "страницы не дублируются")

            let all = try await api.listAll(publicKey: publicLink, path: "/")
            check(all.count == 7, "listAll собирает все 7 объектов, а не только 20")

            let link = try await api.downloadLink(publicKey: publicLink, path: filePath)
            check(PublicURLPolicy.isAllowedDownloadURL(link), "получена допустимая временная ссылка")
            check(link.host != "127.0.0.1", "временная ссылка не ведёт на локальный адрес")

            do {
                _ = try await api.resource(publicKey: "https://disk.yandex.ru/d/InvaliDPublicKey000000", path: "/")
                check(false, "несуществующая ссылка даёт ошибку")
            } catch {
                print("Ожидаемая ошибка несуществующей ссылки: \(error.localizedDescription)")
                check(true, "несуществующая публичная ссылка даёт понятную ошибку")
            }
        } catch {
            print("FAIL: публичный API: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Real file and Range

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-public-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let engine = PublicDownloadEngine(api: api)

        let destination = root.appendingPathComponent("Avia.pdf")
        let snapshots = SnapshotCollector()
        do {
            try await engine.download(
                publicKey: publicLink,
                sourcePath: filePath,
                isDirectory: false,
                destinationURL: destination,
                expectedSize: fileSize,
                allowOverwrite: false
            ) { snapshot in
                snapshots.append(snapshot)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
            let data = try? Data(contentsOf: destination)
            let hash = data.map(Self.sha256Hex)
            print("Размер файла: \(size ?? -1), последний прогресс: \(snapshots.last?.bytes ?? -1)")
            check(size == fileSize, "публичный файл скачан целиком")
            check(hash == fileSHA256, "SHA-256 публичного файла совпадает")
            check(snapshots.last?.bytes == fileSize, "финальный прогресс равен размеру файла")
        } catch {
            print("FAIL: скачивание публичного файла: \(error.localizedDescription)")
            failures += 1
        }

        // Resume from an existing partial by exercising HTTP Range.
        let resumeDestination = root.appendingPathComponent("Avia-resume.pdf")
        let resumePartial = root.appendingPathComponent(".Avia-resume.pdf.downdone-part")
        let resumeSidecar = PublicDownloadEngine.sidecarURL(for: resumePartial)
        if let fullData = try? Data(contentsOf: destination) {
            let prefix = fullData.prefix(500)
            try? Data(prefix).write(to: resumePartial)
            let identity = PublicDownloadEngine.partialIdentity(
                publicKey: publicLink,
                apiPath: filePath,
                expectedSize: fileSize,
                sha256: nil,
                md5: nil
            )
            if let sidecarData = try? JSONEncoder().encode(["identity": identity]) {
                try? sidecarData.write(to: resumeSidecar, options: [.atomic])
            }
            let resumeSnapshots = SnapshotCollector()
            do {
                try await engine.download(
                    publicKey: publicLink,
                    sourcePath: filePath,
                    isDirectory: false,
                    destinationURL: resumeDestination,
                    expectedSize: fileSize,
                    allowOverwrite: false
                ) { snapshot in
                    resumeSnapshots.append(snapshot)
                }
                let resumedData = try? Data(contentsOf: resumeDestination)
                check(resumedData?.count == Int(fileSize), "возобновление после partial завершает файл")
                check(resumedData.map(Self.sha256Hex) == fileSHA256, "возобновлённый файл совпадает по SHA-256")
                check(resumeSnapshots.values.first?.bytes == 500, "Range-прогресс начинается с существующего partial")
                check(!FileManager.default.fileExists(atPath: resumePartial.path), "partial удалён после сборки файла")
                check(!FileManager.default.fileExists(atPath: resumeSidecar.path), "sidecar удалён после сборки файла")
            } catch {
                print("FAIL: Range-возобновление: \(error.localizedDescription)")
                failures += 1
            }
        } else {
            check(false, "есть данные для проверки Range-возобновления")
        }

        // MARK: - Folder download

        let folderDestination = root.appendingPathComponent("Примеры", isDirectory: true)
        let folderProgress = SnapshotCollector()
        do {
            try await engine.download(
                publicKey: publicLink,
                sourcePath: "/",
                isDirectory: true,
                destinationURL: folderDestination,
                expectedSize: nil,
                allowOverwrite: false
            ) { snapshot in
                folderProgress.append(snapshot)
            }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folderDestination.path))?
                .filter { $0.hasSuffix(".pdf") } ?? []
            print("Публичная папка: файлов \(files.count), прогресс \(folderProgress.last?.bytes ?? -1)")
            check(files.count == 7, "публичная папка скачана целиком")
            check(folderProgress.last?.bytes == folderProgress.last?.totalBytes, "итоговый прогресс папки достиг total")
        } catch {
            print("FAIL: скачивание публичной папки: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Nested folders, empty folders, name collisions and traversal

        let mockAPI = MockNestedPublicAPI(realAPI: api)
        let mockDestination = root.appendingPathComponent("MockFolder", isDirectory: true)
        let mockProgress = SnapshotCollector()
        do {
            try await PublicDownloadEngine(api: mockAPI).download(
                publicKey: publicLink,
                sourcePath: "/",
                isDirectory: true,
                destinationURL: mockDestination,
                expectedSize: nil,
                allowOverwrite: false
            ) { snapshot in
                mockProgress.append(snapshot)
            }

            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent("Пустая").path
                ),
                "пустая публичная папка создаётся"
            )
            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent("Вложенная/Подпапка").path
                ),
                "вложенная пустая папка создаётся"
            )
            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent("Вложенная/Вложенный файл.pdf").path
                ),
                "файл во вложенной папке сохраняет структуру"
            )
            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent("Avia.pdf").path
                ),
                "файл с исходным именем скачан"
            )
            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent("avia-2.pdf").path
                ),
                "конфликт имён с разным регистром разрешён уникальным именем"
            )
            check(
                FileManager.default.fileExists(
                    atPath: mockDestination.appendingPathComponent(".._evil.pdf").path
                ),
                "опасное имя нейтрализовано внутри папки"
            )
            check(
                !FileManager.default.fileExists(
                    atPath: root.appendingPathComponent("evil.pdf").path
                ),
                "path traversal не создаёт файл вне папки"
            )

            if let nestedData = try? Data(contentsOf: mockDestination.appendingPathComponent("Вложенная/Вложенный файл.pdf")) {
                check(nestedData.count == Int(fileSize), "вложенный файл скачан целиком")
                check(Self.sha256Hex(nestedData) == fileSHA256, "вложенный файл совпадает по SHA-256")
            } else {
                check(false, "есть вложенный файл для проверки")
            }

            let expectedMockTotal = fileSize * 4
            check(
                mockProgress.last?.bytes == expectedMockTotal,
                "суммарный прогресс публичной папки корректен"
            )
        } catch {
            print("FAIL: вложенная публичная папка: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Expired temporary link refresh

        let expiringAPI = MockExpiringPublicAPI(realAPI: api)
        let expiringDestination = root.appendingPathComponent("expiring.pdf")
        do {
            try await PublicDownloadEngine(api: expiringAPI).download(
                publicKey: publicLink,
                sourcePath: filePath,
                isDirectory: false,
                destinationURL: expiringDestination,
                expectedSize: fileSize,
                allowOverwrite: false
            ) { _ in }
            let data = try? Data(contentsOf: expiringDestination)
            print("Запросов временной ссылки: \(expiringAPI.linkRequests)")
            check(expiringAPI.linkRequests >= 2, "истёкшая временная ссылка запрашивается повторно")
            check(data?.count == Int(fileSize) && data.map(Self.sha256Hex) == fileSHA256, "после обновления ссылки файл скачан целиком")
        } catch {
            print("FAIL: обновление временной ссылки: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Size validation

        let badSizeDestination = root.appendingPathComponent("bad-size.pdf")
        do {
            try await PublicDownloadEngine(api: api).download(
                publicKey: publicLink,
                sourcePath: filePath,
                isDirectory: false,
                destinationURL: badSizeDestination,
                expectedSize: 100,
                allowOverwrite: false
            ) { _ in }
            check(false, "неверный ожидаемый размер обнаруживается")
        } catch {
            print("Ожидаемая ошибка размера: \(error.localizedDescription)")
            check(error.localizedDescription.lowercased().contains("size"), "неверный размер даёт понятную ошибку")
        }

        // MARK: - DownloadManager integration and history

        let historyURL = root.appendingPathComponent("public-history.json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            serviceProvider: { _ in throw PublicAPIError.invalidLink }
        )
        let managerDestination = root.appendingPathComponent("Manager-Avia.pdf")
        let request = DownloadRequest(
            accountID: "public",
            remoteName: "",
            publicKey: publicLink,
            sourcePath: filePath,
            name: "Avia.pdf",
            isDirectory: false,
            expectedSize: fileSize,
            destinationURL: managerDestination,
            allowOverwrite: false
        )
        let jobID = manager.enqueue([request]).first
        let finished = await waitUntil {
            manager.jobs.first { $0.id == jobID }?.status.isTerminal == true
        }
        let job = manager.jobs.first { $0.id == jobID }
        check(finished && job?.status == .completed, "публичная загрузка проходит через общий DownloadManager")
        check(FileManager.default.fileExists(atPath: managerDestination.path), "DownloadManager создаёт публичный файл")
        check(job?.publicKey == publicLink, "публичная ссылка сохраняется в задании")
        let historyText = (try? String(contentsOf: historyURL, encoding: .utf8)) ?? ""
        let historyJSON = (try? Data(contentsOf: historyURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]
        check(
            historyJSON?.contains(where: { $0["publicKey"] as? String == publicLink }) == true,
            "история хранит исходную публичную ссылку"
        )
        check(!historyText.contains("downloader.disk.yandex.ru"), "история не хранит временный URL CDN")
        check(!historyText.contains("mds.storage.yandex.net"), "история не хранит временный URL storage")

        // MARK: - Local HTTP regression tests (integrity, sidecar, If-Range, EOF, checksums)

        if let localServer = try? LocalPublicTestServer() {
            defer { localServer.stop() }
            let base = URL(string: "http://127.0.0.1:\(localServer.port)")!
            let allowLocal: @Sendable (URL) -> Bool = { url in
                url.host == "127.0.0.1"
            }

            // 1. PublicResource decodes optional md5/sha256 & YandexLinkResolver stores them
            let resourceJSON = Data("""
            {
              "name": "doc.bin",
              "path": "/",
              "type": "file",
              "size": 4096,
              "md5": "\(localServer.payloadBMD5)",
              "sha256": "\(localServer.payloadBSHA256)",
              "public_key": "https://disk.yandex.ru/i/testjson"
            }
            """.utf8)
            let decodedResource = try? JSONDecoder().decode(PublicResource.self, from: resourceJSON)
            check(decodedResource?.md5 == localServer.payloadBMD5, "PublicResource декодирует md5")
            check(decodedResource?.sha256 == localServer.payloadBSHA256, "PublicResource декодирует sha256")
            check(decodedResource?.entry.md5 == localServer.payloadBMD5, "PublicLinkEntry сохраняет md5")
            check(decodedResource?.entry.sha256 == localServer.payloadBSHA256, "PublicLinkEntry сохраняет sha256")

            // 2. Cross-link .downdone-part mismatch does NOT splice files from different Yandex links
            let crossDest = root.appendingPathComponent("crosslink.bin")
            let crossPartial = root.appendingPathComponent(".crosslink.bin.downdone-part")
            let crossSidecar = PublicDownloadEngine.sidecarURL(for: crossPartial)
            try? Data(repeating: 0x41, count: 1024).write(to: crossPartial)
            let linkAIdentity = PublicDownloadEngine.partialIdentity(
                publicKey: "https://disk.yandex.ru/d/linkA",
                apiPath: "/shared.bin",
                expectedSize: localServer.payloadSize,
                sha256: localServer.payloadASHA256,
                md5: nil
            )
            if let sidecarData = try? JSONEncoder().encode(["identity": linkAIdentity]) {
                try? sidecarData.write(to: crossSidecar, options: [.atomic])
            }
            let localAPI = LocalMockPublicAPI(routes: [
                "https://disk.yandex.ru/d/linkB|/shared.bin": base.appendingPathComponent("payload-b")
            ])
            let localEngine = PublicDownloadEngine(api: localAPI, isAllowedDownloadURL: allowLocal)
            do {
                try await localEngine.download(
                    publicKey: "https://disk.yandex.ru/d/linkB",
                    sourcePath: "/shared.bin",
                    isDirectory: false,
                    destinationURL: crossDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: false,
                    expectedSHA256: localServer.payloadBSHA256,
                    expectedMD5: localServer.payloadBMD5
                ) { _ in }
                let data = try? Data(contentsOf: crossDest)
                check(data.map(Self.sha256Hex) == localServer.payloadBSHA256, "cross-link .downdone-part не склеивает байты разных ссылок")
                check(!FileManager.default.fileExists(atPath: crossSidecar.path), "cross-link sidecar удалён после финализации")
            } catch {
                check(false, "cross-link тест упал: \(error.localizedDescription)")
            }

            // 3. HTTPRangeDownloader rejects premature EOF when Content-Length is not reached
            let eofPartial = root.appendingPathComponent(".eof.bin.downdone-part")
            do {
                let eofDownloader = try HTTPRangeDownloader(
                    url: base.appendingPathComponent("eof-always"),
                    partialURL: eofPartial,
                    expectedTotal: localServer.payloadSize,
                    isAllowedDownloadURL: allowLocal
                ) { _ in }
                _ = try await eofDownloader.start()
                check(false, "HTTPRangeDownloader отклоняет преждевременный EOF до Content-Length")
            } catch let error as HTTPRangeDownloadError {
                if case .network = error {
                    check(true, "HTTPRangeDownloader отклоняет преждевременный EOF как сетевую ошибку")
                } else {
                    check(false, "HTTPRangeDownloader EOF дал неожиданную ошибку: \(error)")
                }
            } catch {
                check(false, "HTTPRangeDownloader EOF дал неожиданную ошибку: \(error)")
            }

            // 4. Premature EOF recovers via Range + If-Range
            let recoverDest = root.appendingPathComponent("recover.bin")
            let recoverAPI = LocalMockPublicAPI(routes: [
                "https://disk.yandex.ru/d/recover|/file.bin": base.appendingPathComponent("eof-once-then-range")
            ])
            do {
                try await PublicDownloadEngine(api: recoverAPI, isAllowedDownloadURL: allowLocal).download(
                    publicKey: "https://disk.yandex.ru/d/recover",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: recoverDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: false,
                    expectedSHA256: localServer.payloadBSHA256
                ) { _ in }
                let data = try? Data(contentsOf: recoverDest)
                check(data.map(Self.sha256Hex) == localServer.payloadBSHA256, "преждевременный EOF восстанавливается через Range")
            } catch {
                check(false, "восстановление после EOF: \(error.localizedDescription)")
            }

            // 5. If-Range mismatch restarts from offset 0 cleanly
            let ifRangeDest = root.appendingPathComponent("ifrange.bin")
            let ifRangePartial = root.appendingPathComponent(".ifrange.bin.downdone-part")
            let ifRangeSidecar = PublicDownloadEngine.sidecarURL(for: ifRangePartial)
            try? Data(repeating: 0x41, count: 1024).write(to: ifRangePartial)
            let ifRangeIdentity = PublicDownloadEngine.partialIdentity(
                publicKey: "https://disk.yandex.ru/d/ifrange",
                apiPath: "/file.bin",
                expectedSize: localServer.payloadSize,
                sha256: localServer.payloadBSHA256,
                md5: nil
            )
            if let sidecarData = try? JSONSerialization.data(withJSONObject: [
                "identity": ifRangeIdentity,
                "etag": "\"stale-etag\""
            ]) {
                try? sidecarData.write(to: ifRangeSidecar, options: [.atomic])
            }
            let ifRangeAPI = LocalMockPublicAPI(routes: [
                "https://disk.yandex.ru/d/ifrange|/file.bin": base.appendingPathComponent("if-range-check")
            ])
            do {
                try await PublicDownloadEngine(api: ifRangeAPI, isAllowedDownloadURL: allowLocal).download(
                    publicKey: "https://disk.yandex.ru/d/ifrange",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: ifRangeDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: false,
                    expectedSHA256: localServer.payloadBSHA256
                ) { _ in }
                let data = try? Data(contentsOf: ifRangeDest)
                check(data.map(Self.sha256Hex) == localServer.payloadBSHA256, "If-Range mismatch перезапускает файл с нуля и не портит данные")
            } catch {
                check(false, "If-Range mismatch: \(error.localizedDescription)")
            }

            // 6. Checksum verification & no blind skip on corrupted destination of identical size
            let corruptDest = root.appendingPathComponent("corrupt-same-size.bin")
            try? Data(repeating: 0xEE, count: Int(localServer.payloadSize)).write(to: corruptDest)
            let sameSizeAPI = LocalMockPublicAPI(routes: [
                "https://disk.yandex.ru/d/samesize|/file.bin": base.appendingPathComponent("payload-b")
            ])
            let sameSizeEngine = PublicDownloadEngine(api: sameSizeAPI, isAllowedDownloadURL: allowLocal)

            // 6a. allowOverwrite=false must fail with destinationExists
            do {
                try await sameSizeEngine.download(
                    publicKey: "https://disk.yandex.ru/d/samesize",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: corruptDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: false,
                    expectedSHA256: localServer.payloadBSHA256
                ) { _ in }
                check(false, "существующий файл без allowOverwrite не пропускается молча")
            } catch is PublicDownloadConflict {
                check(true, "существующий файл без allowOverwrite возвращает destinationExists")
            } catch {
                check(false, "неожиданная ошибка конфликта: \(error.localizedDescription)")
            }

            // 6b. allowOverwrite=true with corrupted file of identical size MUST re-download
            do {
                try await sameSizeEngine.download(
                    publicKey: "https://disk.yandex.ru/d/samesize",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: corruptDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: true,
                    expectedSHA256: localServer.payloadBSHA256
                ) { _ in }
                let data = try? Data(contentsOf: corruptDest)
                check(data.map(Self.sha256Hex) == localServer.payloadBSHA256, "allowOverwrite=true перезагружает повреждённый файл того же размера")
            } catch {
                check(false, "перезагрузка повреждённого файла: \(error.localizedDescription)")
            }

            // 6c. allowOverwrite=true without checksum does NOT blindly skip destination of identical size
            try? Data(repeating: 0xCC, count: Int(localServer.payloadSize)).write(to: corruptDest)
            do {
                try await sameSizeEngine.download(
                    publicKey: "https://disk.yandex.ru/d/samesize",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: corruptDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: true
                ) { _ in }
                let data = try? Data(contentsOf: corruptDest)
                check(data.map(Self.sha256Hex) == localServer.payloadBSHA256, "allowOverwrite=true без хеша не пропускает файл только по совпадению размера")
            } catch {
                check(false, "перезагрузка без хеша: \(error.localizedDescription)")
            }

            // 6d. Mismatched checksum from server deletes partial + sidecar and throws
            let badHashDest = root.appendingPathComponent("badhash.bin")
            let badHashPartial = root.appendingPathComponent(".badhash.bin.downdone-part")
            let badHashSidecar = PublicDownloadEngine.sidecarURL(for: badHashPartial)
            do {
                try await sameSizeEngine.download(
                    publicKey: "https://disk.yandex.ru/d/samesize",
                    sourcePath: "/file.bin",
                    isDirectory: false,
                    destinationURL: badHashDest,
                    expectedSize: localServer.payloadSize,
                    allowOverwrite: false,
                    expectedSHA256: String(repeating: "0", count: 64)
                ) { _ in }
                check(false, "несовпадение SHA-256 отклоняется")
            } catch {
                check(!FileManager.default.fileExists(atPath: badHashPartial.path), "при несовпадении SHA-256 partial удалён")
                check(!FileManager.default.fileExists(atPath: badHashSidecar.path), "при несовпадении SHA-256 sidecar удалён")
                check(!FileManager.default.fileExists(atPath: badHashDest.path), "при несовпадении SHA-256 итоговый файл не создан")
            }

            // 6e. Unknown-size 0-byte empty response without Content-Length: 0 fails
            let emptyUnknownDest = root.appendingPathComponent("empty-unknown.bin")
            let emptyAPI = LocalMockPublicAPI(routes: [
                "https://disk.yandex.ru/d/empty|/no-cl": base.appendingPathComponent("empty-no-cl"),
                "https://disk.yandex.ru/d/empty|/zero-cl": base.appendingPathComponent("empty-zero-cl")
            ])
            let emptyEngine = PublicDownloadEngine(api: emptyAPI, isAllowedDownloadURL: allowLocal)
            do {
                try await emptyEngine.download(
                    publicKey: "https://disk.yandex.ru/d/empty",
                    sourcePath: "/no-cl",
                    isDirectory: false,
                    destinationURL: emptyUnknownDest,
                    expectedSize: nil,
                    allowOverwrite: false
                ) { _ in }
                check(false, "пустой ответ без Content-Length отклоняется")
            } catch {
                check(!FileManager.default.fileExists(atPath: emptyUnknownDest.path), "пустой ответ без Content-Length не создаёт файл")
            }

            do {
                let explicitZeroDest = root.appendingPathComponent("empty-explicit-zero.bin")
                try await emptyEngine.download(
                    publicKey: "https://disk.yandex.ru/d/empty",
                    sourcePath: "/zero-cl",
                    isDirectory: false,
                    destinationURL: explicitZeroDest,
                    expectedSize: nil,
                    allowOverwrite: false
                ) { _ in }
                check(FileManager.default.fileExists(atPath: explicitZeroDest.path), "явный Content-Length: 0 разрешён")
            } catch {
                check(false, "явный Content-Length: 0 упал: \(error.localizedDescription)")
            }
        } else {
            check(false, "локальный тестовый сервер VerifyPublic не запустился")
        }

        print("Временный каталог теста: \(root.path)")
        if failures == 0 {
            print("ИТОГ: все проверки пройдены")
        } else {
            print("ИТОГ: ошибок — \(failures)")
        }
        exit(failures == 0 ? 0 : 1)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class SnapshotCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PublicProgressSnapshot] = []

    var values: [PublicProgressSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var last: PublicProgressSnapshot? {
        values.last
    }

    func append(_ snapshot: PublicProgressSnapshot) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }
}


private final class MockNestedPublicAPI: YandexPublicAPIProtocol, @unchecked Sendable {
    let realAPI: YandexPublicAPI
    private let fileSize: Int64 = 1_729_622
    private let publicLink = "https://disk.yandex.ru/d/4Z0GsDwfR4gkPA"

    init(realAPI: YandexPublicAPI) {
        self.realAPI = realAPI
    }

    func resource(publicKey: String, path: String, limit: Int?, offset: Int?) async throws -> PublicResource {
        let items = try await listAll(publicKey: publicKey, path: path)
        return PublicResource(
            name: "MockFolder",
            path: "/",
            type: "dir",
            size: nil,
            mimeType: nil,
            modified: nil,
            publicKey: publicKey,
            publicURL: publicLink,
            embedded: PublicResourceEmbedded(
                items: items,
                total: items.count,
                limit: limit,
                offset: offset ?? 0,
                path: "/"
            )
        )
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        switch path {
        case "/":
            return [
                directory("Пустая", "/Пустая"),
                directory("Вложенная", "/Вложенная"),
                file("Avia.pdf", "/Avia.pdf"),
                file("avia.pdf", "/avia.pdf"),
                file("../evil.pdf", "/../evil.pdf")
            ]
        case "/Вложенная":
            return [
                directory("Подпапка", "/Вложенная/Подпапка"),
                file("Вложенный файл.pdf", "/Вложенная/Вложенный файл.pdf")
            ]
        case "/Пустая", "/Вложенная/Подпапка":
            return []
        default:
            return []
        }
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        try await realAPI.downloadLink(publicKey: publicLink, path: "/Avia.pdf")
    }

    private func directory(_ name: String, _ path: String) -> PublicResource {
        PublicResource(
            name: name,
            path: path,
            type: "dir",
            size: nil,
            mimeType: nil,
            modified: Date(),
            publicKey: publicLink,
            publicURL: publicLink,
            embedded: nil
        )
    }

    private func file(_ name: String, _ path: String) -> PublicResource {
        PublicResource(
            name: name,
            path: path,
            type: "file",
            size: fileSize,
            mimeType: "application/pdf",
            modified: Date(),
            publicKey: publicLink,
            publicURL: publicLink,
            embedded: nil
        )
    }
}

private final class MockExpiringPublicAPI: YandexPublicAPIProtocol, @unchecked Sendable {
    let realAPI: YandexPublicAPI
    private let lock = NSLock()
    private var requests = 0
    private let publicLink = "https://disk.yandex.ru/d/4Z0GsDwfR4gkPA"

    init(realAPI: YandexPublicAPI) {
        self.realAPI = realAPI
    }

    var linkRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func resource(publicKey: String, path: String, limit: Int?, offset: Int?) async throws -> PublicResource {
        PublicResource(
            name: "file.pdf",
            path: "/",
            type: "file",
            size: 1_729_622,
            mimeType: "application/pdf",
            modified: nil,
            publicKey: publicKey,
            publicURL: publicLink,
            embedded: nil
        )
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        []
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        let requestNumber = nextRequestNumber()
        if requestNumber == 1 {
            return URL(string: "https://mds.storage.yandex.net/expired")!
        }
        return try await realAPI.downloadLink(publicKey: publicLink, path: "/Avia.pdf")
    }

    private func nextRequestNumber() -> Int {
        lock.lock()
        defer { lock.unlock() }
        requests += 1
        return requests
    }
}

private final class LocalMockPublicAPI: YandexPublicAPIProtocol, @unchecked Sendable {
    private let routes: [String: URL]

    init(routes: [String: URL]) {
        self.routes = routes
    }

    func resource(publicKey: String, path: String, limit: Int?, offset: Int?) async throws -> PublicResource {
        throw PublicAPIError.notFound
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        []
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        guard let url = routes["\(publicKey)|\(path)"] else {
            throw PublicAPIError.notFound
        }
        return url
    }
}

private final class LocalPublicTestServer {
    let port: Int
    let payloadSize: Int64 = 4096
    let payloadASHA256: String
    let payloadBSHA256: String
    let payloadBMD5: String
    private let process: Process
    private let scriptURL: URL

    init() throws {
        let payloadA = Data(repeating: 0x41, count: 4096)
        let payloadB = Data((0..<4096).map { UInt8(($0 * 7 + 13) & 0xFF) })
        payloadASHA256 = SHA256.hash(data: payloadA).map { String(format: "%02x", $0) }.joined()
        payloadBSHA256 = SHA256.hash(data: payloadB).map { String(format: "%02x", $0) }.joined()
        payloadBMD5 = Insecure.MD5.hash(data: payloadB).map { String(format: "%02x", $0) }.joined()

        let serverCode = """
        import sys, threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from urllib.parse import urlparse

        PAYLOAD_B = bytes((i * 7 + 13) & 0xFF for i in range(4096))
        STATE_LOCK = threading.Lock()
        STATE = {"eof_once": 0}

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, fmt, *args): pass
            def do_GET(self):
                path = urlparse(self.path).path
                if path == "/payload-b":
                    self.serve_payload(PAYLOAD_B, etag='"b-v1"')
                elif path == "/eof-always":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(PAYLOAD_B)))
                    self.end_headers()
                    self.wfile.write(PAYLOAD_B[:1000])
                    self.wfile.flush()
                    self.close_connection = True
                elif path == "/eof-once-then-range":
                    with STATE_LOCK:
                        STATE["eof_once"] += 1
                        attempt = STATE["eof_once"]
                    if attempt == 1:
                        self.send_response(200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(len(PAYLOAD_B)))
                        self.send_header("ETag", '"b-v1"')
                        self.send_header("Accept-Ranges", "bytes")
                        self.end_headers()
                        self.wfile.write(PAYLOAD_B[:1000])
                        self.wfile.flush()
                        self.close_connection = True
                    else:
                        self.serve_payload(PAYLOAD_B, etag='"b-v1"')
                elif path == "/if-range-check":
                    if_range = self.headers.get("If-Range")
                    if if_range == '"b-v1"':
                        self.serve_payload(PAYLOAD_B, etag='"b-v1"')
                    else:
                        self.send_response(200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(len(PAYLOAD_B)))
                        self.send_header("ETag", '"b-v1"')
                        self.end_headers()
                        self.wfile.write(PAYLOAD_B)
                elif path == "/empty-no-cl":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    self.wfile.write(b"0\\r\\n\\r\\n")
                elif path == "/empty-zero-cl":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            def serve_payload(self, data, etag):
                total = len(data)
                rh = self.headers.get("Range")
                if rh and rh.startswith("bytes="):
                    spec = rh[6:].split(",", 1)[0].strip()
                    left, right = spec.split("-", 1)
                    start = int(left) if left else 0
                    end = min(int(right), total - 1) if right else total - 1
                    if start >= total:
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{total}")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    body = data[start:end + 1]
                    self.send_response(206)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                    self.send_header("ETag", etag)
                    self.send_header("Accept-Ranges", "bytes")
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(total))
                    self.send_header("ETag", etag)
                    self.send_header("Accept-Ranges", "bytes")
                    self.end_headers()
                    self.wfile.write(data)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        print(f"PORT={server.server_address[1]}", flush=True)
        server.serve_forever()
        """

        scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-verify-public-server-\(UUID().uuidString).py")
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
        guard portLine.hasPrefix("PORT="),
              let parsedPort = Int(portLine.dropFirst("PORT=".count)) else {
            process.terminate()
            try? FileManager.default.removeItem(at: scriptURL)
            throw NSError(domain: "VerifyPublic", code: 1)
        }
        port = parsedPort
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
