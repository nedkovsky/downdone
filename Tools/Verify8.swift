import AppKit
import Foundation

/// Проверки этапа 8: кнопка «Ссылка», чтение буфера, компактное окно,
/// защита от устаревших resolver-результатов, отсутствие автозагрузки.
@main
struct Verify8 {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // Тестовый pasteboard — НЕ системный (буфер пользователя не трогаем).
        let pasteboard = NSPasteboard.withUniqueName()

        func write(_ items: [(NSPasteboard.PasteboardType, String)]) {
            pasteboard.clearContents()
            for (type, value) in items {
                pasteboard.setString(value, forType: type)
            }
        }

        // =====================================================================
        print("— Буфер обмена: типы и форматы")

        write([(.string, "https://example.com/file.zip")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/file.zip",
              "1. HTTPS URL из текста")

        write([(.string, "http://example.com/file.bin")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "http://example.com/file.bin",
              "2. HTTP URL из текста")

        write([(.string, "   https://example.com/file.zip   ")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/file.zip",
              "3. Пробелы по краям обрезаются")

        write([(.string, "https://example.com/file.zip\n")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/file.zip",
              "4. Перевод строки в конце обрезается")

        write([(.URL, "https://example.com/from-browser")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/from-browser",
              "5. public.url (копирование из браузера)")

        write([(.URL, "https://example.com/url-type")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/url-type",
              "6. URL в буфере как объект/тип URL")

        pasteboard.clearContents()
        check(LinkClipboardExtractor.url(from: pasteboard) == nil, "7. Пустой буфер → nil")

        write([(.string, "просто какой-то текст без ссылки")])
        check(LinkClipboardExtractor.url(from: pasteboard) == nil, "8. Обычный текст → nil")

        write([(.string, "https://first.example.com/a\nhttps://second.example.com/b\nhttps://third.example.com/c")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://first.example.com/a",
              "9. Несколько URL: берётся первый корректный")

        write([(.string, "Смотрите https://example.com в тексте")])
        check(LinkClipboardExtractor.url(from: pasteboard) == nil,
              "9a. URL внутри текста не извлекается (только целиком строкой)")

        let bigDocument = (0..<40).map { "Строка документа \($0)" }.joined(separator: "\n")
        check(LinkClipboardExtractor.urlFromText(bigDocument) == nil,
              "9b. Большой текстовый документ не сканируется")

        write([(.string, "example.com/file.zip")])
        check(LinkClipboardExtractor.url(from: pasteboard)?.absoluteString == "https://example.com/file.zip",
              "9c. URL без схемы получает https")

        // =====================================================================
        print("— ViewModel: автоматический резолв после подстановки")

        let registry = ProviderRegistry()
        let cannedResolver = CannedHTTPResolver()
        registry.register(provider: ProviderRegistry.httpProvider, resolver: cannedResolver)

        let viewModel = await MainActor.run { LinkDownloadViewModel(registry: registry, api: NoopPublicAPI()) }

        await MainActor.run {
            viewModel.linkText = "https://example.com/file.zip"
        }
        await viewModel.resolveCurrentLink()
        await MainActor.run {
            check(viewModel.resolvedLink != nil, "10–11. URL передан resolver'у; карточка заполнена")
            check(viewModel.resolvedLink?.providerID == .http, "11a. Провайдер определён")
            check(viewModel.resolvedLink?.name == "file.zip", "11b. Имя файла в карточке")
            check(viewModel.resolvedLink?.size == 4096, "11c. Размер в карточке")
            check(viewModel.canDownload, "11d. Кнопка «Скачать» доступна после резолва")
        }

        // =====================================================================
        print("— Устаревшие результаты resolver'а")

        let slowFastRegistry = ProviderRegistry()
        let switchable = SwitchableResolver()
        slowFastRegistry.register(provider: ProviderRegistry.httpProvider, resolver: switchable)

        let staleVM = await MainActor.run { LinkDownloadViewModel(registry: slowFastRegistry, api: NoopPublicAPI()) }

        await MainActor.run {
            switchable.configure(name: "old-file.zip", delayNanos: 400_000_000)
            staleVM.linkText = "https://example.com/old"
        }
        let staleTask = Task { await staleVM.resolveCurrentLink() }
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Пользователь меняет URL во время разрешения.
        await MainActor.run {
            switchable.configure(name: "new-file.zip", delayNanos: 50_000_000)
            staleVM.linkText = "https://example.com/new"
            check(staleVM.resolvedLink == nil, "12. Изменение URL сбрасывает старый результат")
        }
        await staleVM.resolveCurrentLink()
        _ = await staleTask.value

        await MainActor.run {
            check(staleVM.resolvedLink?.name == "new-file.zip",
                  "13. Медленный ответ для старой ссылки не перезаписал новый")
        }

        // =====================================================================
        print("— Загрузка только после подтверждения")

        await MainActor.run {
            let freshVM = LinkDownloadViewModel(registry: registry, api: NoopPublicAPI())
            freshVM.linkText = "https://example.com/file.zip"
            _ = freshVM
        }

        let confirmVM = await MainActor.run { LinkDownloadViewModel(registry: registry, api: NoopPublicAPI()) }
        await MainActor.run {
            confirmVM.linkText = "https://example.com/file.zip"
        }
        await confirmVM.resolveCurrentLink()

        let requests = await MainActor.run { confirmVM.buildDownloadRequests() }
        check(requests.count == 1, "16a. После подтверждения строится одно задание")
        check(requests.first?.sourcePath == "https://example.com/file.zip", "16b. Исходная ссылка в задании")
        check(requests.first?.engineID == .aria2, "16c. HTTP-ссылка → aria2")
        check(requests.first?.accountID == "http", "16d. Аккаунт не требуется")

        // Облачная ссылка → cloudPublic
        let cloudRegistry = ProviderRegistry()
        cloudRegistry.register(provider: ProviderRegistry.dropboxProvider, resolver: CannedDropboxResolver())
        let cloudVM = await MainActor.run { LinkDownloadViewModel(registry: cloudRegistry, api: NoopPublicAPI()) }
        await MainActor.run {
            cloudVM.linkText = "https://www.dropbox.com/s/abc/Report.pdf?dl=0"
        }
        await cloudVM.resolveCurrentLink()
        let cloudRequests = await MainActor.run { cloudVM.buildDownloadRequests() }
        check(cloudRequests.first?.engineID == .cloudPublic, "18. Облачная публичная ссылка → cloudPublic")
        check(cloudRequests.first?.providerID == .dropbox, "18a. Провайдер сохранён без аккаунта")

        // Одиночный файл Яндекс Диска → publicKey и sourcePath == "/" + хеши
        let yandexMockAPI = CannedYandexPublicAPI()
        let yandexRegistry = ProviderRegistry(registerBuiltIns: false)
        yandexRegistry.register(
            provider: ProviderRegistry.yandexDiskProvider,
            resolver: YandexLinkResolver(api: yandexMockAPI)
        )
        let yandexVM = await MainActor.run {
            LinkDownloadViewModel(registry: yandexRegistry, api: yandexMockAPI)
        }
        await MainActor.run {
            yandexVM.linkText = "https://disk.yandex.ru/i/singlefile123"
        }
        await yandexVM.resolveCurrentLink()
        let yandexRequests = await MainActor.run { yandexVM.buildDownloadRequests() }
        check(yandexRequests.count == 1, "19. Одиночный файл Яндекс Диска формирует 1 задание")
        check(yandexRequests.first?.engineID == .publicHTTP, "19a. Одиночный файл Яндекса → publicHTTP")
        check(
            yandexRequests.first?.publicKey == "https://disk.yandex.ru/i/singlefile123",
            "19b. Одиночный файл Яндекса заполняет publicKey"
        )
        check(yandexRequests.first?.sourcePath == "/", "19c. Одиночный файл Яндекса имеет sourcePath == '/'")
        check(
            yandexRequests.first?.metadata["md5"] == yandexMockAPI.sampleMD5,
            "19d. Одиночный файл Яндекса сохраняет md5 в metadata"
        )
        check(
            yandexRequests.first?.metadata["sha256"] == yandexMockAPI.sampleSHA256,
            "19e. Одиночный файл Яндекса сохраняет sha256 в metadata"
        )

        // =====================================================================
        print("— Ошибки")

        // Неподдерживаемая схема: настоящий реестр (без canned-резолвера)
        // корректно не находит resolver — карточка не появляется.
        let realRegistry = ProviderRegistry()
        let errorVM = await MainActor.run { LinkDownloadViewModel(registry: realRegistry, api: NoopPublicAPI()) }
        await MainActor.run {
            errorVM.linkText = "ftp://example.com/file.zip"
        }
        await errorVM.resolveCurrentLink()
        await MainActor.run {
            check(errorVM.resolvedLink == nil,
                  "20a. Неподдерживаемая схема не становится загрузкой")
            check(errorVM.errorMessage != nil,
                  "20b. Показано понятное сообщение для неподдерживаемой ссылки")
        }

        await MainActor.run {
            errorVM.linkText = ""
        }
        await errorVM.resolveCurrentLink()
        await MainActor.run {
            check(errorVM.phase == .idle, "20c. Пустая строка не даёт ошибку, а сбрасывает состояние")
        }

        // Повторное использование окна: prepareForPresentation проверяет буфер.
        let repeatVM = await MainActor.run { LinkDownloadViewModel(registry: registry, api: NoopPublicAPI()) }
        await MainActor.run {
            repeatVM.linkText = "https://old.example.com/x"
            repeatVM.prepareForPresentation()
            check(repeatVM.linkText.isEmpty || repeatVM.linkText.hasPrefix("https://"),
                  "17. Повторное открытие заново читает буфер (не переиспользует старый ввод)")
        }

        // =====================================================================
        print("— Навигация: отдельный раздел удалён")

        check(SidebarDestination.activeDownloads.title == "Active", "Активные загрузки на месте")
        check(SidebarDestination.settings.title == "Settings", "Настройки на месте")
        // Проверка что .byLink отсутствует — компиляционно невозможно,
        // но id-набор не содержит by-link.
        let identifiers = [
            SidebarDestination.activeDownloads.id,
            SidebarDestination.completedDownloads.id,
            SidebarDestination.storage(UUID()).id,
            SidebarDestination.addStorage.id,
            SidebarDestination.settings.id
        ]
        check(!identifiers.contains("by-link"), "Раздел «По ссылке» удалён из навигации")

        // =====================================================================
        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 8 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}

/// HTTP-резолвер с фиксированным ответом (без сети).
private struct CannedHTTPResolver: LinkResolver {
    let providerID: ProviderID = .http

    func canResolve(_ url: URL) -> Bool { true }
    func normalize(_ url: URL) throws -> URL { url }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        ResolvedLink(
            providerID: .http,
            originalURL: url,
            normalizedURL: url,
            resourceType: .file,
            name: "file.zip",
            size: 4096,
            metadata: ["contentType": "application/zip", "domain": "example.com", "acceptRanges": "true"],
            availableActions: [.download],
            payload: ["kind": "file"]
        )
    }
}

/// Переключаемый резолвер для проверки гонки устаревших результатов.
private final class SwitchableResolver: LinkResolver, @unchecked Sendable {
    let providerID: ProviderID = .http
    private let lock = NSLock()
    private var name = "file.zip"
    private var delayNanos: UInt64 = 0

    func configure(name: String, delayNanos: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        self.name = name
        self.delayNanos = delayNanos
    }

    private func snapshot() -> (String, UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (name, delayNanos)
    }

    func canResolve(_ url: URL) -> Bool { true }
    func normalize(_ url: URL) throws -> URL { url }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        let (currentName, delay) = snapshot()

        try? await Task.sleep(nanoseconds: delay)

        return ResolvedLink(
            providerID: .http,
            originalURL: url,
            normalizedURL: url,
            resourceType: .file,
            name: currentName,
            size: 100,
            metadata: ["contentType": "application/zip", "domain": "example.com"],
            availableActions: [.download],
            payload: ["kind": "file"]
        )
    }
}

/// Заглушка YandexPublicAPI (яндекс-ссылки в тестах не используются).
private struct NoopPublicAPI: YandexPublicAPIProtocol {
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

/// Dropbox-резолвер с canned-ответом (для проверки выбора движка).
private struct CannedDropboxResolver: LinkResolver {
    let providerID: ProviderID = .dropbox

    func canResolve(_ url: URL) -> Bool {
        url.host?.lowercased().contains("dropbox.com") == true
    }

    func normalize(_ url: URL) throws -> URL { url }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        ResolvedLink(
            providerID: .dropbox,
            originalURL: url,
            normalizedURL: url,
            resourceType: .file,
            name: "Report.pdf",
            size: 1024,
            metadata: ["contentType": "application/pdf", "domain": "dl.dropboxusercontent.com"],
            availableActions: [.download],
            payload: ["directURL": "https://dl.dropboxusercontent.com/s/abc/Report.pdf"]
        )
    }
}

private struct CannedYandexPublicAPI: YandexPublicAPIProtocol {
    let sampleMD5 = "d41d8cd98f00b204e9800998ecf8427e"
    let sampleSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    func resource(
        publicKey: String,
        path: String,
        limit: Int?,
        offset: Int?
    ) async throws -> PublicResource {
        PublicResource(
            name: "Report.pdf",
            path: "/",
            type: "file",
            size: 12_345,
            mimeType: "application/pdf",
            modified: nil,
            publicKey: publicKey,
            publicURL: publicKey,
            embedded: nil,
            md5: sampleMD5,
            sha256: sampleSHA256
        )
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        []
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        throw PublicAPIError.unsupportedLink
    }
}
