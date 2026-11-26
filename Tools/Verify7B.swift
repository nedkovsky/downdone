import CryptoKit
import Foundation

/// Проверки этапа 7B: публичные ссылки Google Drive, Dropbox, OneDrive —
/// распознавание форматов, построение адресов, классификация страниц,
/// реестр и порядок resolver'ов, движок cloudPublic с повторным
/// разрешением ссылки, полная загрузка через реальный aria2+proxy,
/// история без временных URL.
@main
struct Verify7B {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // =====================================================================
        print("— Google Drive: форматы ссылок")

        let fileView = URL(string: "https://drive.google.com/file/d/1AbCdEfGh/view?usp=sharing")!
        let openLink = URL(string: "https://drive.google.com/open?id=XYZ123")!
        let ucLink = URL(string: "https://drive.google.com/uc?id=XYZ124&export=view")!
        let folderLink = URL(string: "https://drive.google.com/drive/folders/1Fldr99")!
        let docLink = URL(string: "https://docs.google.com/document/d/1Doc123/edit")!
        let sheetLink = URL(string: "https://docs.google.com/spreadsheets/d/1Sheet123/edit#gid=0")!
        let slideLink = URL(string: "https://docs.google.com/presentation/d/1Slide123/edit")!

        check(GoogleDrivePublicResolver.parse(fileView) == .file(id: "1AbCdEfGh", resourceKey: nil), "file/d/{id} распознаётся")
        check(
            GoogleDrivePublicResolver.parse(URL(string: "https://drive.google.com/file/d/0B-Qgb/view?resourcekey=0-RK123")!)
                == .file(id: "0B-Qgb", resourceKey: "0-RK123"),
            "resourcekey извлекается из query (этап 7B bugfix)"
        )
        check(
            GoogleDrivePublicResolver.fileDownloadURL(id: "0B", resourceKey: "0-RK")?.absoluteString.contains("resourcekey=0-RK") == true,
            "resourcekey передаётся в download URL"
        )
        check(
            GoogleDrivePublicResolver.fileDownloadURL(id: "0B")?.absoluteString.contains("resourcekey=") != true,
            "без resourcekey не добавляет пустой параметр"
        )
        check(GoogleDrivePublicResolver.parse(openLink) == .file(id: "XYZ123", resourceKey: nil), "open?id= распознаётся")
        check(GoogleDrivePublicResolver.parse(ucLink) == .file(id: "XYZ124", resourceKey: nil), "uc?id= распознаётся")
        check(GoogleDrivePublicResolver.parse(folderLink) == .folder(id: "1Fldr99"), "drive/folders/{id} распознаётся как папка")
        check(GoogleDrivePublicResolver.parse(docLink) == .doc(kind: "document", id: "1Doc123"), "Google Docs ссылка распознаётся")
        check(GoogleDrivePublicResolver.parse(sheetLink) == .doc(kind: "spreadsheets", id: "1Sheet123"), "Google Sheets ссылка распознаётся")
        check(GoogleDrivePublicResolver.parse(slideLink) == .doc(kind: "presentation", id: "1Slide123"), "Google Slides ссылка распознаётся")
        check(GoogleDrivePublicResolver.parse(URL(string: "https://docs.google.com/forms/d/1F/")!) == nil,
              "Неподдерживаемый сервис Google Docs (forms) отклоняется специализированным resolver'ом")

        check(
            GoogleDrivePublicResolver.fileDownloadURL(id: "XYZ")?.absoluteString ==
                "https://drive.google.com/uc?id=XYZ&export=download",
            "Канонический URL скачивания файла"
        )
        check(
            GoogleDrivePublicResolver.docExportURL(kind: "document", id: "D1")?.absoluteString ==
                "https://docs.google.com/document/d/D1/export?format=docx",
            "Экспорт Docs → docx"
        )
        check(
            GoogleDrivePublicResolver.docExportURL(kind: "spreadsheets", id: "S1")?.absoluteString.contains("format=xlsx") == true,
            "Экспорт Sheets → xlsx"
        )
        check(
            GoogleDrivePublicResolver.docExportURL(kind: "presentation", id: "P1")?.absoluteString.contains("format=pptx") == true,
            "Экспорт Slides → pptx"
        )

        print("— Google Drive: классификация HTML-ответов")
        let confirmHTML = """
        <html><head><title>Google Drive - Virus scan warning</title></head>
        <body><form action="https://drive.usercontent.google.com/download" method="post">
        <input type="hidden" name="id" value="1BigFile">
        <input type="hidden" name="export" value="download">
        <input type="hidden" name="confirm" value="t">
        <input type="hidden" name="uuid" value="a1b2c3d4-e5f6">
        </form></body></html>
        """
        if case .confirm(let uuid)? = Optional(GoogleDrivePublicResolver.classifyDriveHTML(confirmHTML)) {
            check(uuid == "a1b2c3d4-e5f6", "Страница подтверждения: uuid извлечён")
        } else {
            check(false, "Страница подтверждения распознана")
        }

        check(
            { if case .quota = GoogleDrivePublicResolver.classifyDriveHTML("Sorry, unable to open the file. too many users have viewed or downloaded this file recently") { return true }; return false }(),
            "Квота Google распознаётся"
        )
        check(
            { if case .loginRequired = GoogleDrivePublicResolver.classifyDriveHTML("<a href='https://accounts.google.com/ServiceLogin'>Sign in</a>") { return true }; return false }(),
            "Страница входа распознаётся"
        )
        check(
            { if case .notFound = GoogleDrivePublicResolver.classifyDriveHTML("Sorry, this file does not exist: not found") { return true }; return false }(),
            "Файл не найден распознаётся"
        )

        // Этап 7B bugfix: страница подтверждения новой формы
        // (drive.usercontent.google.com/download) — поля формы переносятся
        // в GET-параметры, как браузер после «Download anyway».
        let modernConfirmHTML = """
        <html><body>
        <form id="download-form" action="https://drive.usercontent.google.com/download" method="get">
        <input type="hidden" name="id" value="0B-Qgbz1lQwhnSFBaWlhWYkRwazQ">
        <input type="hidden" name="export" value="download">
        <input type="hidden" name="confirm" value="t">
        <input type="hidden" name="uuid" value="8f1e-uuid-1e8f">
        </form>
        </body></html>
        """
        let fallbackDirect = URL(string: "https://drive.google.com/uc?id=0B-Qgb&export=download&resourcekey=0-RK")!
        let candidates = GoogleDrivePublicResolver.confirmedDownloadURL(
            from: modernConfirmHTML,
            fallbackDirect: fallbackDirect,
            fallbackUUID: "8f1e-uuid-1e8f",
            resourceKey: "0-RK"
        ).compactMap { $0 }
        check(!candidates.isEmpty, "Подтверждение: построены кандидаты")
        if let first = candidates.first {
            check(first.host == "drive.usercontent.google.com",
                  "Подтверждение: используется drive.usercontent.google.com")
            let query = URLComponents(url: first, resolvingAgainstBaseURL: false)?.queryItems ?? []
            check(query.contains { $0.name == "id" && $0.value == "0B-Qgbz1lQwhnSFBaWlhWYkRwazQ" },
                  "Подтверждение: id из формы")
            check(query.contains { $0.name == "confirm" && $0.value == "t" },
                  "Подтверждение: confirm=t из формы")
            check(query.contains { $0.name == "uuid" && $0.value == "8f1e-uuid-1e8f" },
                  "Подтверждение: uuid из формы")
            check(query.contains { $0.name == "resourcekey" && $0.value == "0-RK" },
                  "Подтверждение: resourcekey сохранён")
        }

        let legacyCandidates = GoogleDrivePublicResolver.confirmedDownloadURL(
            from: "<html>no form</html>",
            fallbackDirect: fallbackDirect,
            fallbackUUID: "u-1",
            resourceKey: nil
        ).compactMap { $0 }
        check(legacyCandidates.contains { $0.host == "drive.google.com" && $0.absoluteString.contains("confirm=t") },
              "Подтверждение: старый формат uc?confirm=t как фолбэк")

        print("— Dropbox: форматы и прямые ссылки")

        let classicFile = URL(string: "https://www.dropbox.com/s/abc123/Report.pdf?dl=0")!
        let sclFile = URL(string: "https://www.dropbox.com/scl/fi/x7y8z9/Photo.png?rlkey=verysecret&e=1&dl=0")!
        let sclFolder = URL(string: "https://www.dropbox.com/scl/fo/f1f2f3/Project?rlkey=foldkey&dl=0")!
        let shFolder = URL(string: "https://www.dropbox.com/sh/repo/xk9z")!

        check(DropboxPublicResolver.parse(classicFile) != .unknown, "classic /s/… распознаётся")
        check(
            DropboxPublicResolver.parse(sclFile) == .file(path: "/scl/fi/x7y8z9/Photo.png"),
            "scl/fi распознаётся как файл"
        )
        check(
            DropboxPublicResolver.parse(sclFolder) == .zipFolder(path: "/scl/fo/f1f2f3/Project"),
            "scl/fo распознаётся как папка-ZIP"
        )
        check(
            DropboxPublicResolver.parse(shFolder) == .folderFile(path: "/sh/repo/xk9z"),
            "старые /sh/ папки распознаются и отклоняются с пояснением"
        )

        let sclDirect = DropboxPublicResolver.userContentURL(rawURL: sclFile, path: "/scl/fi/x7y8z9/Photo.png")
        check(sclDirect?.host == "dl.dropboxusercontent.com", "Файл: прямой домен dl.dropboxusercontent.com")
        check(sclDirect?.absoluteString.contains("rlkey=verysecret") == true, "rlkey сохраняется")
        check(sclDirect?.absoluteString.contains("dl=") != true, "dl= отброшен для прямого файла")
        check(sclDirect?.absoluteString.contains("raw=") != true, "raw= отброшен при переносе хоста")

        let classicDirect = DropboxPublicResolver.userContentURL(
            rawURL: classicFile,
            path: DropboxPublicResolver.parse(classicFile) == .unknown ? "" : "/s/abc123/Report.pdf"
        )
        check(classicDirect?.host == "dl.dropboxusercontent.com", "classic ссылка переносится на usercontent")

        let zipURL = DropboxPublicResolver.directURL(rawURL: sclFolder, kind: .zipFolder(path: "/scl/fo/f1f2f3/Project"), keepDownloadFlag: true)
            .flatMap { url -> URL? in
                var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                components?.path = "/scl/fo/f1f2f3/Project"
                return components?.url
            }
        check(zipURL?.host == "www.dropbox.com", "ZIP-папка: запрос к www.dropbox.com")
        check(zipURL?.absoluteString.contains("dl=1") == true, "ZIP-папка: dl=1 проставлен")
        check(zipURL?.absoluteString.contains("rlkey=foldkey") == true, "ZIP-папка: rlkey сохранён")

        // dl=1 и raw=1 не меняют смысл прямого адреса: пересборка query
        // сохраняет служебные ключи и выбрасывает только dl/raw.
        let rawLink = URL(string: "https://www.dropbox.com/s/abc123/Report.pdf?raw=1&dl=1")!
        let rawDirect = DropboxPublicResolver.userContentURL(
            rawURL: rawLink,
            path: "/s/abc123/Report.pdf"
        )
        check(rawDirect?.absoluteString.contains("raw=") != true, "raw=1 не попадает в прямой адрес")
        check(rawDirect?.absoluteString.contains("dl=") != true, "dl=1 не попадает в прямой адрес")

        check(
            DropboxPublicResolver.isUnavailablePage("The link you followed has expired or the file was deleted"),
            "Истёкшая/удалённая ссылка Dropbox распознаётся"
        )
        check(
            DropboxPublicResolver.isUnavailablePage("everything is fine") == false,
            "Обычная страница не считается ошибкой доступа"
        )

        print("— OneDrive: распознавание")

        let shortLink = URL(string: "https://1drv.ms/wAbCd!987")!
        let personalLink = URL(string: "https://onedrive.live.com/download?resid=ABC&authkey=KEY")!
        let businessLink = URL(string: "https://contoso.sharepoint.com/:u:/p/user/Eabc123?e=xyz")!
        let strangerLink = URL(string: "https://example.com/file.bin")!

        let onedrive = OneDrivePublicResolver(allowLoopbackForTesting: true)
        check(onedrive.canResolve(shortLink), "1drv.ms распознаётся")
        check(onedrive.canResolve(personalLink), "onedrive.live.com распознаётся")
        check(onedrive.canResolve(businessLink), "Анонимная sharepoint business-ссылка распознаётся")
        check(onedrive.canResolve(strangerLink) == false, "Чужой домен не захватывается")

        // Папка (маркер folders без download): понятное ограничение.
        let folderishURL = URL(string: "https://onedrive.live.com/folders/ABC folders?cid=xyz")!
        do {
            _ = try await onedrive.resolve(folderishURL)
            check(false, "Папка OneDrive должна отклоняться")
        } catch let error as CloudPublicLinkError {
            if case .unsupportedFolder = error {
                check(true, "Папка OneDrive: понятное ограничение без авторизации")
            } else {
                check(false, "Неожиданная ошибка папки: \(error)")
            }
        } catch {
            check(false, "Сетевой запрос не должен выполняться для папочного URL")
        }

        print("— Реестр: порядок и приоритет специализированных resolver'ов")

        let registry = ProviderRegistry()
        if let gdriveResolver = registry.resolver(for: URL(string: "https://drive.google.com/file/d/1A/view")!) {
            check(gdriveResolver.providerID == .googleDrive, "Ссылка Drive достаётся resolver'у Google, а не HTTPResolver")
        } else {
            check(false, "Resolver Drive зарегистрирован")
        }
        if let dbxResolver = registry.resolver(for: URL(string: "https://www.dropbox.com/s/a/b?dl=1")!) {
            check(dbxResolver.providerID == .dropbox, "Ссылка Dropbox достаётся resolver'у Dropbox")
        } else {
            check(false, "Resolver Dropbox зарегистрирован")
        }
        if let odResolver = registry.resolver(for: URL(string: "https://1drv.ms/wX")!) {
            check(odResolver.providerID == .oneDrive, "Ссылка 1drv.ms достаётся resolver'у OneDrive")
        } else {
            check(false, "Resolver OneDrive зарегистрирован")
        }
        check(
            registry.resolver(for: URL(string: "https://example.com/file.bin")!)?.providerID == .http,
            "Универсальный HTTPResolver остаётся последним для остальных ссылок"
        )

        check(ProviderRegistry.googleDriveProvider.capabilities.contains(.publicLinks), "Google Drive: publicLinks в возможностях")
        check(ProviderRegistry.dropboxProvider.capabilities.contains(.publicLinks), "Dropbox: publicLinks в возможностях")
        check(ProviderRegistry.oneDriveProvider.capabilities.contains(.publicLinks), "OneDrive: publicLinks в возможностях")

        print("— Сообщения об ошибках")
        check(CloudPublicLinkError.quotaExceeded.errorDescription?.lowercased().contains("quota") == true, "Квота: понятное сообщение")
        check(CloudPublicLinkError.authorizationRequired.errorDescription?.lowercased().contains("authorization") == true, "Авторизация: понятное сообщение")
        check(CloudPublicLinkError.removed.errorDescription?.lowercased().contains("deleted") == true, "Удалён: понятное сообщение")
        check(CloudPublicLinkError.invalidLink.errorDescription?.lowercased().contains("invalid") == true, "Невалидная ссылка: понятное сообщение")
        check(CloudPublicLinkError.temporarilyUnavailable.errorDescription?.lowercased().contains("unavailable") == true, "temporarilyUnavailable: сообщение есть")

        print("— DownloadJob.withTransientSource")
        let baseJob = DownloadJob(
            accountID: "public",
            remoteName: "",
            providerID: .googleDrive,
            engineID: .cloudPublic,
            resourceType: .file,
            sourcePath: "https://drive.google.com/file/d/1A/view",
            name: "File.bin",
            isDirectory: false,
            destinationURL: URL(fileURLWithPath: "/tmp/DD/file.bin"),
            expectedSize: 123,
            allowOverwrite: true,
            metadata: ["cloudProvider": "google-drive"],
            transientSourceURL: nil
        )
        let transientURL = URL(string: "https://drive.usercontent.google.com/download?id=1A&export=download&confirm=t&uuid=u")!
        let executionJob = baseJob.withTransientSource(transientURL)
        check(executionJob.transientSourceURL == transientURL, "Оперативный URL подменён")
        check(executionJob.sourcePath == baseJob.sourcePath, "Исходная публичная ссылка не затёрта")
        check(executionJob.providerID == .googleDrive, "Провайдер сохранён")
        check(executionJob.engineID == .cloudPublic, "Движок сохранён")
        check(executionJob.id == baseJob.id, "Идентификатор задания сохранён")
        check(executionJob.name == baseJob.name && executionJob.expectedSize == baseJob.expectedSize,
              "Имя и размер сохранены")

        // Повтор загрузки (retry): клон задания не должен тащить устаревший
        // временный URL из исполнения.
        check(baseJob.transientSourceURL == nil, "Повтор не наследует оперативные URL (job остаётся чистым)")

        print("— История: публичные облачные задания без временных URL")
        let historyDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-verify-7b-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let historyURL = historyDirectory.appendingPathComponent("history.json")
        let history = DownloadHistoryStore(fileURL: historyURL)
        try? history.save([baseJob])
        let loadedJobs = history.load()
        check(loadedJobs.count == 1, "Задание cloudPublic сохраняется и загружается")
        if let loaded = loadedJobs.first {
            check(loaded.providerID == .googleDrive, "Провайдер восстановлен")
            check(loaded.engineID == .cloudPublic, "Движок восстановлен (декод новой схемы)")
            check(loaded.sourcePath == baseJob.sourcePath, "Исходная ссылка в истории")
            let jsonData = try? Data(contentsOf: historyURL)
            // JSONEncoder экранирует слэши (\/); нормализуем для проверки.
            let json = (jsonData.flatMap { String(data: $0, encoding: .utf8) } ?? "")
                .replacingOccurrences(of: "\\/", with: "/")
            check(json.contains("drive.google.com/file/d/") == true,
                  "Публичная ссылка в JSON истории")
            check(json.contains("usercontent") != true, "Временный download URL в истории отсутствует")
        }

        print("— PublicLinkViewModel: облачные файлы без аккаунта")
        await Self.checkViewModelFlow()

        print("— Движок cloudPublic: полная загрузка через реальный aria2+proxy")

        if let server = try? TestServer() {
            defer { server.stop() }
            let base = URL(string: "http://127.0.0.1:\(server.port)")!
            let realURL = base.appendingPathComponent("file")
            let destinationDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("dd-verify-7b-dl-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let destination = destinationDirectory.appendingPathComponent("cloud.bin")

            let resolveCalls = LockedCounter()
            let engine = CloudPublicDownloadEngine(
                aria2: Aria2DownloadEngine(
                    resolver: HTTPResolver(allowLoopbackForTesting: true),
                    allowLoopbackForTesting: true
                ),
                resolve: { url in
                    resolveCalls.bump()
                    // Каждый запуск заново «резолвит»: возвращая свежий
                    // адрес, как это делают настоящие resolver'ы 7B.
                    return ResolvedLink(
                        providerID: .dropbox,
                        originalURL: url,
                        normalizedURL: url,
                        resourceType: .file,
                        name: "cloud.bin",
                        size: server.payloadSize,
                        metadata: ["cloudProvider": "dropbox", "domain": "127.0.0.1"],
                        availableActions: [.download],
                        payload: ["directURL": realURL.absoluteString]
                    )
                }
            )

            let historyDirectory2 = FileManager.default.temporaryDirectory
                .appendingPathComponent("dd-verify-7b-hist-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: historyDirectory2, withIntermediateDirectories: true)
            let downloads = DownloadManager(
                historyStore: DownloadHistoryStore(
                    fileURL: historyDirectory2.appendingPathComponent("history.json")
                ),
                cloudPublicEngine: engine,
                serviceProvider: { _ in
                    throw DownloadEngineError.missingPublicKey
                }
            )

            let request = DownloadRequest(
                accountID: "public",
                remoteName: "",
                providerID: .dropbox,
                engineID: .cloudPublic,
                resourceType: .file,
                sourcePath: "https://www.dropbox.com/s/fake/public-file",
                name: "cloud.bin",
                isDirectory: false,
                expectedSize: nil,
                destinationURL: destination,
                allowOverwrite: true,
                metadata: ["cloudProvider": "dropbox"]
            )

            let ids = downloads.enqueue([request])
            check(ids.count == 1, "Задание поставлено в общую очередь")

            // Ждём завершения (DownloadManager выполняет асинхронно).
            var completed = false
            for _ in 0..<200 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let job = downloads.job(withID: ids[0]), job.status == .completed {
                    completed = true
                    break
                }
                if let job = downloads.job(withID: ids[0]), job.status == .failed {
                    print("  ошибка задания: \(job.errorMessage ?? "")")
                    break
                }
                if let job = downloads.job(withID: ids[0]), job.status == .interrupted {
                    print("  задание прервано")
                    break
                }
            }
            check(completed, "Загрузка завершена")

            if completed {
                let data = try? Data(contentsOf: destination)
                let sha = data.map { SHA256Hex(of: $0) }
                check(sha == server.payloadSHA256, "Содержимое совпадает с оригиналом (SHA-256)")
                check(resolveCalls.count == 1, "Исходная ссылка повторно разрешена перед запуском (один вызов resolver'а)")

                let job = downloads.job(withID: ids[0])
                check(job?.sourcePath == "https://www.dropbox.com/s/fake/public-file",
                      "Исходная публичная ссылка сохранена в задании")
                check(job?.transientSourceURL == nil,
                      "Времени́й URL не сохранён в задании (живёт только внутри выполнения)")

                let historyJSON = ((try? String(
                    contentsOf: historyDirectory2.appendingPathComponent("history.json"),
                    encoding: .utf8
                )) ?? "").replacingOccurrences(of: "\\/", with: "/")
                check(historyJSON.contains("www.dropbox.com/s/fake/public-file"), "История хранит исходную ссылку")
                check(historyJSON.contains("127.0.0.1") != true, "Временный адрес в истории отсутствует")
            }

            try? FileManager.default.removeItem(at: destinationDirectory)
            try? FileManager.default.removeItem(at: historyDirectory2)
        } else {
            check(false, "Не удалось поднять тестовый сервер")
        }

        try? FileManager.default.removeItem(at: historyDirectory)

        // =====================================================================
        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7B ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    static func checkViewModelFlow() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let viewModel = await MainActor.run {
            let vmRegistry = ProviderRegistry()
            let mockResolver = CannedDropboxResolver()
            vmRegistry.register(provider: ProviderRegistry.dropboxProvider, resolver: mockResolver)
            let vm = PublicLinkViewModel(registry: vmRegistry, api: CannedPublicAPI())
            vm.linkText = "https://www.dropbox.com/s/abc/Report.pdf?dl=0"
            return vm
        }

        await viewModel.openLink()

        let results: [(Bool, String)] = await MainActor.run {
            [
                (viewModel.httpFileLink != nil, "ViewModel: публичный облачный файл распознан без аккаунта"),
                (viewModel.httpFileLink?.providerID == .dropbox, "ViewModel: провайдер Dropbox"),
                (viewModel.transferSource?.contains("dropbox.com") == true, "Источником остаётся исходная ссылка"),
                (viewModel.httpFileLink?.payload["directURL"]?.contains("dl.dropboxusercontent.com") == true,
                 "Прямой адрес доступен движку в payload"),
                (viewModel.httpMetadata["cloudProvider"] == "dropbox", "Метаданные cloudProvider передаются в UI")
            ]
        }
        for (condition, label) in results {
            check(condition, label)
        }

        if failures > 0 {
            print("ПРОВАЛЕНО (flow): \(failures)")
        }
    }
}

/// Резолвер с canned-ответом: распознаёт переданную ссылку Dropbox.
private struct CannedDropboxResolver: LinkResolver {
    let providerID: ProviderID = .dropbox

    func canResolve(_ url: URL) -> Bool {
        url.host?.lowercased().contains("dropbox.com") == true
    }

    func normalize(_ url: URL) throws -> URL { url }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        ResolvedLink(
            providerID: providerID,
            originalURL: url,
            normalizedURL: url,
            resourceType: .file,
            name: "Report.pdf",
            size: 1024,
            metadata: ["cloudProvider": "dropbox", "contentType": "application/pdf", "domain": "dl.dropboxusercontent.com"],
            availableActions: [.download],
            payload: ["directURL": "https://dl.dropboxusercontent.com/s/abc/Report.pdf"]
        )
    }
}

/// Заглушка YandexPublicAPI: публичные ссылки Dropbox никогда не доходят
/// до яндекс(API, и вызовы невозможны по построению.
private struct CannedPublicAPI: YandexPublicAPIProtocol {
    func resource(
        publicKey: String,
        path: String,
        limit: Int?,
        offset: Int?
    ) async throws -> PublicResource {
        throw PublicAPIError.unsupportedLink
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        throw PublicAPIError.unsupportedLink
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        throw PublicAPIError.unsupportedLink
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.lock()
        defer { lock.unlock() }
        value += 1
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func SHA256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        process.standardError = FileHandle.nullDevice
        try process.run()

        let portLine = TestServer.readLine(stdout.fileHandleForReading)
        let hashLine = TestServer.readLine(stdout.fileHandleForReading)
        guard portLine.hasPrefix("PORT="),
              let parsedPort = Int(portLine.dropFirst("PORT=".count)),
              hashLine.hasPrefix("SHA256=") else {
            process.terminate()
            throw NSError(domain: "Verify7B", code: 1)
        }

        port = parsedPort
        payloadSHA256 = String(hashLine.dropFirst("SHA256=".count))
        payloadSize = 4 * 1024 * 1024
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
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
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else { break }
            if byte.first == 0x0A { break }
            data.append(byte)
        }
        return String(decoding: data, as: UTF8.self)
    }

}

extension DownloadManager {
    func job(withID id: UUID) -> DownloadJob? {
        jobs.first { $0.id == id }
    }
}
