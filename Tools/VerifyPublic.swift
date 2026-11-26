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
        if let fullData = try? Data(contentsOf: destination) {
            let prefix = fullData.prefix(500)
            try? Data(prefix).write(to: resumePartial)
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
                check(resumeSnapshots.values.contains { $0.bytes >= 500 }, "Range-прогресс начинается с существующего partial")
                check(!FileManager.default.fileExists(atPath: resumePartial.path), "partial удалён после сборки файла")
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
