import Foundation

// MARK: - Общие ошибки публичных ссылок

enum CloudPublicLinkError: LocalizedError, Equatable {
    case invalidLink
    case removed
    case accessRestricted
    case authorizationRequired
    case quotaExceeded
    case temporarilyUnavailable
    case unsupportedFolder(String)
    case resolveFailed(String)
    case tooManyRedirects

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            L10n.t("Invalid link: could not extract the resource ID.")
        case .removed:
            L10n.t("The file has been deleted or access has been restricted by the owner.")
        case .accessRestricted:
            L10n.t("Access restricted: the owner has disabled public access to this resource.")
        case .authorizationRequired:
            L10n.t("Authorization is required for this resource: anonymous downloads are not allowed. Open the page in your browser and follow the service's instructions.")
        case .quotaExceeded:
            L10n.t("Download quota exceeded for this resource. Please try again later — Google limits downloads of popular files.")
        case .temporarilyUnavailable:
            L10n.t("The service is temporarily unavailable. Please try again later.")
        case .unsupportedFolder(let details):
            L10n.f("Downloading this public folder is not supported without connecting an account. %@", details)
        case .resolveFailed(let details):
            L10n.f("Could not resolve file: %@", details)
        case .tooManyRedirects:
            L10n.t("Too many redirects while opening the link.")
        }
    }
}

// MARK: - Ограниченная загрузка HTML (метаданные)

/// Небольшая ограниченная загрузка HTML-страниц (страницы подтверждения,
/// ошибки доступа, логина) для распознавания сценария без скачивания тела
/// ресурса. Размер ограничивается при чтении, каждый запрос использует
/// проверенный адрес назначения, cookies отключены.
struct CloudPublicHTMLProbe: Sendable {
    let allowLoopbackForTesting: Bool
    /// Google Drive возвращает страницу предпросмотра до ∼2 МБ
    /// (полное веб-приложение). Подтверждение «Virus scan» — небольшой фрагмент,
    /// но редиректы без resourcekey возвращают полную страницу.
    let maxBytes: Int

    init(allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting,
         maxBytes: Int = 2 * 1024 * 1024) {
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.maxBytes = maxBytes
    }

    func fetch(_ url: URL) async throws -> String {
        let client = HTTPProbeClient(allowLoopbackForTesting: allowLoopbackForTesting)
        var current = url
        for redirectCount in 0...5 {
            do {
                let (response, body) = try await client.fetch(current, maxBodyBytes: maxBytes)
                if [301, 302, 303, 307, 308].contains(response.statusCode) {
                    guard redirectCount < 5 else { break }
                    guard let next = response.redirectURL else {
                        throw CloudPublicLinkError.invalidLink
                    }
                    current = next
                    continue
                }
                return String(decoding: body, as: UTF8.self)
            } catch HTTPProbeError.bodyTooLarge {
                throw CloudPublicLinkError.resolveFailed(L10n.t("service page is too large"))
            }
        }
        throw CloudPublicLinkError.tooManyRedirects
    }
}

// MARK: - Google Drive

/// Публичные ссылки Google Drive и Google Docs без OAuth.
///
/// Поддерживаемые форматы входных ссылок:
/// - `drive.google.com/file/d/{id}/view`
/// - `drive.google.com/open?id={id}`
/// - `drive.google.com/uc?id={id}`
/// - `drive.google.com/drive/folders/{id}` (возвращается понятное ограничение)
/// - `docs.google.com/document/d/{id}/...`
/// - `docs.google.com/spreadsheets/d/{id}/...`
/// - `docs.google.com/presentation/d/{id}/...`
///
/// Скачивание анонимное, через официальные URL `uc`/`export` и
/// `drive.usercontent.google.com/download` (страница подтверждения
/// больших файлов проходит с `confirm=t&uuid=…`). Подключённый аккаунт
/// пользователя не используется; cookies не передаются.
struct GoogleDrivePublicResolver: LinkResolver {
    let providerID: ProviderID = .googleDrive

    private let http: HTTPResolver
    private let htmlProbe: CloudPublicHTMLProbe
    private let allowLoopbackForTesting: Bool

    init(
        http: HTTPResolver = HTTPResolver(),
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) {
        self.http = http
        self.htmlProbe = CloudPublicHTMLProbe(allowLoopbackForTesting: allowLoopbackForTesting)
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    // MARK: Парсинг

    enum Kind: Equatable, Sendable {
        case file(id: String, resourceKey: String?)
        case folder(id: String)
        case doc(kind: String, id: String)
    }

    /// Извлекает resourcekey из query-параметров исходной ссылки.
    static func extractResourceKey(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "resourcekey" })?.value
    }

    static func parse(_ url: URL) -> Kind? {
        guard let host = url.host?.lowercased(),
              host == "drive.google.com" || host == "docs.google.com" else {
            return nil
        }
        let resourceKey = extractResourceKey(url)
        let path = url.path
        let queryID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value

        if let queryID, !queryID.isEmpty,
           host == "drive.google.com",
           ["/open", "/uc", "/u", ""].contains(path) || path.isEmpty {
            return .file(id: queryID, resourceKey: resourceKey)
        }

        // /file/d/{id}, /folders/{id}, /drive/folders/{id}
        let segments = path.split(separator: "/").map(String.init)
        if host == "drive.google.com" {
            if segments.count >= 3, segments[0] == "file", segments[1] == "d", !segments[2].isEmpty {
                return .file(id: segments[2], resourceKey: resourceKey)
            }
            var folderIndex: Int?
            if segments.count >= 2, segments[0] == "drive", segments[1] == "folders" {
                folderIndex = 2
            } else if segments.first == "folders", segments.count >= 2 {
                folderIndex = 1
            } else if segments.first == "drive", segments.dropFirst(2).first == "folders" {
                folderIndex = 3
            }
            if let index = folderIndex, index < segments.count, !segments[index].isEmpty {
                return .folder(id: segments[index])
            }
        }

        if host == "docs.google.com", segments.count >= 2, segments[1] == "d" {
            let kindRaw = segments[0]
            let docKind: String?
            switch kindRaw {
            case "document": docKind = "document"
            case "spreadsheets": docKind = "spreadsheets"
            case "presentation": docKind = "presentation"
            default: docKind = nil
            }
            if let docKind, segments.count >= 3, !segments[2].isEmpty {
                return .doc(kind: docKind, id: segments[2])
            }
        }
        return nil
    }

    /// Канонический URL анонимной загрузки файла. Сохраняет resourcekey
    /// (Google требует его для файлов с ограниченным доступом; без него
    /// сервер отдаёт HTML-страницу вместо файла).
    static func fileDownloadURL(id: String, resourceKey: String? = nil) -> URL? {
        var url = "https://drive.google.com/uc?id=\(id)&export=download"
        if let resourceKey, !resourceKey.isEmpty {
            // URL-кодируем resourcekey для безопасности
            let encoded = resourceKey.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
            ) ?? resourceKey
            url += "&resourcekey=\(encoded)"
        }
        return URL(string: url)
    }

    /// Канонический URL экспорта публичного документа Google.
    /// Формат по умолчанию: Docs → docx, Sheets → xlsx, Slides → pptx.
    static func docExportURL(kind: String, id: String) -> URL? {
        let format: String
        switch kind {
        case "spreadsheets": format = "xlsx"
        case "presentation": format = "pptx"
        default: format = "docx"
        }
        return URL(string: "https://docs.google.com/\(kind)/d/\(id)/export?format=\(format)")
    }

    func canResolve(_ url: URL) -> Bool {
        Self.parse(url) != nil
    }

    func normalize(_ url: URL) throws -> URL {
        try HTTPURLPolicy.normalizedURL(
            from: url.absoluteString,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
    }

    // MARK: Разрешение

    func resolve(_ url: URL) async throws -> ResolvedLink {
        guard let kind = Self.parse(url) else {
            throw CloudPublicLinkError.invalidLink
        }

        switch kind {
        case .folder:
            // Стабильного анонимного способа перечислить или скачать папку
            // Google Drive нет: API требует OAuth, веб-архив требует сессию.
            throw CloudPublicLinkError.unsupportedFolder(
                L10n.t("Public Google Drive folders are only available in a browser; there is no unauthenticated listing API.")
            )

        case .doc(let docKind, let id):
            return try await resolveDoc(url: url, kind: docKind, id: id)

        case .file(let id, let resourceKey):
            return try await resolveFile(url: url, id: id, resourceKey: resourceKey)
        }
    }

    private func resolveFile(url: URL, id: String, resourceKey: String?) async throws -> ResolvedLink {
        guard let direct = Self.fileDownloadURL(id: id, resourceKey: resourceKey) else {
            throw CloudPublicLinkError.invalidLink
        }
        let info = try await http.analyze(direct)
        if info.kind == .file {
            return link(
                original: url,
                direct: direct,
                name: info.name.isEmpty ? L10n.t("Google Drive File") : info.name,
                size: info.size,
                metadata: info.metadata
            )
        }

        // HTML вместо файла: страница подтверждения (большие файлы),
        // вход, ошибка доступа или квота. Распознаём по содержимому.
        let html = try await htmlProbe.fetch(info.finalURL)
        let page = Self.classifyDriveHTML(html)

        switch page {
        case .confirm(let uuid):
            // Страница «Virus scan warning». Современный Google отдаёт её
            // формой на drive.usercontent.google.com/download: переносим все
            // скрытые поля формы (id, export, confirm, uuid, resourcekey)
            // в GET-параметры. Это ровно те параметры, что браузер
            // добавляет при нажатии «Download anyway».
            let confirmed = Self.confirmedDownloadURL(
                from: html,
                fallbackDirect: direct,
                fallbackUUID: uuid,
                resourceKey: resourceKey
            )

            var lastHTML: String?
            for candidate in confirmed {
                guard let candidate else { continue }
                let confirmedInfo = try await http.analyze(candidate)
                if confirmedInfo.kind == .file {
                    return link(
                        original: url,
                        direct: candidate,
                        name: confirmedInfo.name.isEmpty ? L10n.t("Google Drive File") : confirmedInfo.name,
                        size: confirmedInfo.size,
                        metadata: confirmedInfo.metadata,
                        confirmed: true
                    )
                }
                lastHTML = try? await htmlProbe.fetch(confirmedInfo.finalURL)
                if let lastHTML, case .quota = Self.classifyDriveHTML(lastHTML) {
                    throw CloudPublicLinkError.quotaExceeded
                }
            }
            _ = lastHTML

            // Автоподтверждение не удалось (Google изменил форму, включил
            // проверку на робота и т.п.). Не подменяем сценарий молча:
            // отдаём страницу предпросмотра, чтобы пользователь мог пройти
            // подтверждение во встроенном браузере вручную.
            return previewFallback(
                url: url,
                html: html,
                info: info,
                reason: .confirmationRequired
            )

        case .quota:
            throw CloudPublicLinkError.quotaExceeded
        case .loginRequired:
            // Публичный доступ требует входа: браузер — единственный путь.
            return previewFallback(
                url: url,
                html: html,
                info: info,
                reason: .authorizationRequired
            )
        case .notFound:
            throw CloudPublicLinkError.removed
        case .unknown:
            // Страница предпросмотра/ошибки без явного текста: пробуем
            // «Download anyway» один раз, иначе отдаём страницу в браузер.
            let candidates = Self.confirmedDownloadURL(
                from: html,
                fallbackDirect: direct,
                fallbackUUID: nil,
                resourceKey: resourceKey
            ).compactMap { $0 }
            for candidate in candidates {
                if let confirmedInfo = try? await http.analyze(candidate),
                   confirmedInfo.kind == .file {
                    return link(
                        original: url,
                        direct: candidate,
                        name: confirmedInfo.name.isEmpty ? L10n.t("Google Drive File") : confirmedInfo.name,
                        size: confirmedInfo.size,
                        metadata: confirmedInfo.metadata,
                        confirmed: true
                    )
                }
            }
            return previewFallback(
                url: url,
                html: html,
                info: info,
                reason: .confirmationRequired
            )
        }
    }

    /// Страница для ручного подтверждения во встроенном браузере:
    /// обычная web-страница без автоматического скачивания.
    private func previewFallback(
        url: URL,
        html: String,
        info: HTTPResourceInfo,
        reason: CloudBrowserRequiredReason = .confirmationRequired
    ) -> ResolvedLink {
        var meta = info.metadata
        meta["cloudProvider"] = providerID.rawValue
        meta["manualConfirmation"] = "true"
        meta["browserReason"] = reason.rawValue
        meta["browserMessage"] = CloudLinkErrorClassifier.defaultBrowserGuidance
        _ = html
        return ResolvedLink(
            providerID: providerID,
            originalURL: url,
            normalizedURL: url,
            resourceType: .webPage,
            name: L10n.t("Google Drive File: confirm in browser"),
            size: nil,
            metadata: meta,
            availableActions: [],
            payload: [
                "kind": "webPage",
                "manualConfirmation": "true",
                "browserReason": reason.rawValue
            ]
        )
    }

    /// Строит кандидатов на авто-подтверждение страницы «Virus scan».
    ///
    /// Порядок:
    /// 1. drive.usercontent.google.com/download + все скрытые поля формы
    ///    (как браузер после «Download anyway»);
    /// 2. то же на исходном uc-URL с confirm=t&uuid=… (старый формат);
    /// 3. прямой URL с resourcekey (форма без полей).
    static func confirmedDownloadURL(
        from html: String,
        fallbackDirect: URL,
        fallbackUUID: String?,
        resourceKey: String?
    ) -> [URL?] {
        var candidates: [URL?] = []

        let fields = extractFormFields(html)
        let formAction = extractFormAction(html) ?? "https://drive.usercontent.google.com/download"

        if !fields.isEmpty, let actionURL = URL(string: formAction) {
            var components = URLComponents(url: actionURL, resolvingAgainstBaseURL: false)
            var items = components?.queryItems ?? []
            for (name, value) in fields where !value.isEmpty {
                if !items.contains(where: { $0.name == name }) {
                    items.append(URLQueryItem(name: name, value: value))
                }
            }
            if let resourceKey, !resourceKey.isEmpty,
               !items.contains(where: { $0.name == "resourcekey" }) {
                items.append(URLQueryItem(name: "resourcekey", value: resourceKey))
            }
            components?.queryItems = items
            candidates.append(components?.url)
        }

        // Старый формат: uc?id=…&export=download&confirm=t&uuid=…
        var legacy = URLComponents(url: fallbackDirect, resolvingAgainstBaseURL: false)
        var legacyItems = legacy?.queryItems ?? []
        if !legacyItems.contains(where: { $0.name == "confirm" }) {
            legacyItems.append(URLQueryItem(name: "confirm", value: "t"))
        }
        if let fallbackUUID, !legacyItems.contains(where: { $0.name == "uuid" }) {
            legacyItems.append(URLQueryItem(name: "uuid", value: fallbackUUID))
        }
        legacy?.queryItems = legacyItems
        candidates.append(legacy?.url)

        // Последний шанс: исходный прямой URL (может уже содержать resourcekey).
        candidates.append(fallbackDirect)

        return candidates
    }

    /// Скрытые поля формы подтверждения (name/value).
    static func extractFormFields(_ html: String) -> [(String, String)] {
        let pattern = "<input[^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var fields: [(String, String)] = []

        for match in regex.matches(in: html, options: [], range: range) {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            guard let name = attributeValue("name", in: tag) else { continue }
            let value = attributeValue("value", in: tag) ?? ""
            fields.append((name, value))
        }
        return fields
    }

    /// Адрес формы подтверждения (`<form action="...">`).
    static func extractFormAction(_ html: String) -> String? {
        let pattern = "<form[^>]*action=\"([^\"]+)\""
        guard let range = html.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        let matched = String(html[range])
        guard let actionRange = matched.range(of: "action=\"([^\"]+)\"", options: .regularExpression) else {
            return nil
        }
        let raw = String(matched[actionRange])
            .replacingOccurrences(of: "action=\"", with: "")
            .replacingOccurrences(of: "\"", with: "")
        if raw.hasPrefix("http") {
            return raw
        }
        if raw.hasPrefix("/") {
            return "https://drive.usercontent.google.com" + raw
        }
        return nil
    }

    private static func attributeValue(_ attribute: String, in tag: String) -> String? {
        let pattern = "\(attribute)=\"([^\"]*)\""
        guard let range = tag.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        let matched = String(tag[range])
        guard let valueRange = matched.range(of: "=\"([^\"]*)\"", options: .regularExpression) else {
            return nil
        }
        return String(matched[valueRange])
            .replacingOccurrences(of: "=\"", with: "")
            .replacingOccurrences(of: "\"", with: "")
    }

    private func resolveDoc(url: URL, kind: String, id: String) async throws -> ResolvedLink {
        guard let direct = Self.docExportURL(kind: kind, id: id) else {
            throw CloudPublicLinkError.invalidLink
        }
        let info = try await http.analyze(direct)
        if info.kind == .file {
            return link(
                original: url,
                direct: direct,
                name: info.name.isEmpty ? L10n.t("Google Document") : info.name,
                size: info.size,
                metadata: info.metadata,
                isGoogleDoc: true
            )
        }

        // Экспорт не удался: документ закрыт или требует входа.
        let html = try await htmlProbe.fetch(info.finalURL)
        let page = Self.classifyDriveHTML(html)
        switch page {
        case .quota:
            throw CloudPublicLinkError.quotaExceeded
        case .loginRequired, .unknown:
            throw CloudPublicLinkError.authorizationRequired
        case .notFound:
            throw CloudPublicLinkError.removed
        case .confirm:
            throw CloudPublicLinkError.resolveFailed(
                L10n.t("This Google Document does not support public export in this format.")
            )
        }
    }

    // MARK: Классификация HTML-страниц

    enum DrivePage: Equatable, Sendable {
        case confirm(uuid: String?)
        case quota
        case loginRequired
        case notFound
        case unknown
    }

    /// Разбирает страницы Google Drive. Извлекает uuid формы подтверждения
    /// («Virus scan warning»), распознаёт квоту, страницы входа и ошибки.
    static func classifyDriveHTML(_ html: String) -> DrivePage {
        let lowered = html.lowercased()

        if lowered.contains("virus scan warning")
            || lowered.contains("google drive cannot scan this file for viruses")
            || lowered.contains("cannot scan this file") {
            let uuid = extractFormValue(html, name: "uuid")
                ?? firstMatch(html, pattern: "uuid=([A-Za-z0-9-]+)")
            return .confirm(uuid: uuid)
        }
        if lowered.contains("too many users have viewed or downloaded this file recently")
            || lowered.contains("quota")
            || lowered.contains("tried to download at the same time") {
            return .quota
        }
        if lowered.contains("sign in")
            || lowered.contains("accounts.google.com")
            || lowered.contains("login") {
            return .loginRequired
        }
        if lowered.contains("not found")
            || lowered.contains("file you have requested does not exist")
            || lowered.contains("sorry, unable to open the file") {
            return .notFound
        }
        return .unknown
    }

    private static func extractFormValue(_ html: String, name: String) -> String? {
        firstMatch(html, pattern: "name=\"\(name)\"[^>]*value=\"([^\"]*)\"")
            ?? firstMatch(html, pattern: "value=\"([^\"]*)\"[^>]*name=\"\(name)\"")
    }

    private static func firstMatch(_ text: String, pattern: String) -> String? {
        guard let range = text.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        let match = String(text[range])
        let groups = match
            .range(of: "\"([^\"]*)\"$", options: .regularExpression)
            .map { String(match[$0]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        return groups
    }

    private func link(
        original: URL,
        direct: URL,
        name: String,
        size: Int64?,
        metadata: [String: String],
        confirmed: Bool = false,
        isGoogleDoc: Bool = false
    ) -> ResolvedLink {
        var payload = ["directURL": direct.absoluteString]
        if confirmed { payload["confirmed"] = "true" }
        if isGoogleDoc { payload["googleDoc"] = "true" }
        var meta = metadata
        meta["cloudProvider"] = providerID.rawValue
        return ResolvedLink(
            providerID: providerID,
            originalURL: original,
            normalizedURL: original,
            resourceType: .file,
            name: PublicURLPolicy.safeLocalName(name),
            size: size,
            metadata: meta,
            availableActions: [.download],
            payload: payload
        )
    }
}

// MARK: - Dropbox

/// Публичные shared-ссылки Dropbox без OAuth.
///
/// Поддерживаемые форматы:
/// - `dropbox.com/s/{slug}/{name}` и `www.dropbox.com/s/...`
/// - `dropbox.com/scl/fi/{id}/{name}?rlkey=…` (files)
/// - `dropbox.com/scl/fo/{id}/{name}?rlkey=…` (папки → ZIP штатным
///   механизмом «Download as ZIP», `dl=1`)
///
/// Прямой адрес строится на `dl.dropboxusercontent.com` с сохранением
/// `rlkey` (для новых ссылок он обязателен), параметры `dl`/`raw`
/// отбрасываются. Реальные download URL после редиректов остаются
/// в памяти и повторно проходят SSRF-проверки aria2 proxy.
struct DropboxPublicResolver: LinkResolver {
    let providerID: ProviderID = .dropbox

    private let http: HTTPResolver
    private let allowLoopbackForTesting: Bool

    init(
        http: HTTPResolver = HTTPResolver(),
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) {
        self.http = http
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    enum Kind: Equatable, Sendable {
        case file(path: String)
        case folderFile(path: String)
        case zipFolder(path: String)
        case unknown
    }

    static func parse(_ url: URL) -> Kind {
        guard let host = url.host?.lowercased(),
              host == "dropbox.com" || host == "www.dropbox.com"
              || host == "dl.dropboxusercontent.com" else {
            return .unknown
        }

        let segments = url.path.split(separator: "/").map(String.init)
        // /s/{slug}/{name}
        if segments.first == "s", segments.count >= 2 {
            if segments.count >= 3 {
                return .file(path: "/s/" + segments[1] + "/" + segments[2])
            }
            return .file(path: "/s/" + segments[1])
        }
        // /scl/fi/{id}/{name} — файл
        if segments.count >= 2, segments[0] == "scl", segments[1] == "fi" {
            var name = segments.count >= 4 ? segments[3] : "file"
            if name.isEmpty { name = "file" }
            return .file(path: "/scl/fi/\(segments[2])/\(name)")
        }
        // /scl/fo/{id}/{name} — папка (ZIP)
        if segments.count >= 2, segments[0] == "scl", segments[1] == "fo" {
            var name = segments.count >= 4 ? segments[3] : "folder"
            if name.isEmpty { name = "folder" }
            return .zipFolder(path: "/scl/fo/\(segments[2])/\(name)")
        }
        // /sh/{slug}/{key} — старые папки: штатного ZIP-эндпоинта нет.
        if segments.first == "sh" {
            return .folderFile(path: url.path)
        }
        return .unknown
    }

    /// Прямой адрес dl.dropboxusercontent.com: сохраняет rlkey, отбрасывает
    /// dl/raw (usercontent уже отдаёт контент). Для ZIP-папок dl=1 нужен
    /// на www.dropbox.com — адрес строится отдельно.
    static func directURL(
        rawURL: URL,
        kind: Kind,
        keepDownloadFlag: Bool
    ) -> URL? {
        var components = URLComponents(url: rawURL, resolvingAgainstBaseURL: false)
        guard var path = components?.path else { return nil }
        if path.hasSuffix("/") {
            path = String(path.dropLast())
        }

        var items = (components?.queryItems ?? []).filter { item in
            if keepDownloadFlag, item.name == "dl" { return true }
            return item.name != "dl" && item.name != "raw"
        }

        if keepDownloadFlag {
            items.append(URLQueryItem(name: "dl", value: "1"))
        }
        components?.queryItems = items.isEmpty ? nil : items
        components?.host = "www.dropbox.com"
        components?.scheme = "https"
        components?.path = path
        return components?.url
    }

    static func userContentURL(rawURL: URL, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "dl.dropboxusercontent.com"
        components.path = path
        let items = URLComponents(url: rawURL, resolvingAgainstBaseURL: false)?
            .queryItems?.filter { $0.name != "dl" && $0.name != "raw" } ?? []
        components.queryItems = items.isEmpty ? nil : items
        return components.url
    }

    func canResolve(_ url: URL) -> Bool {
        Self.parse(url) != .unknown
    }

    func normalize(_ url: URL) throws -> URL {
        try HTTPURLPolicy.normalizedURL(
            from: url.absoluteString,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        let kind = Self.parse(url)
        switch kind {
        case .unknown:
            throw CloudPublicLinkError.invalidLink

        case .folderFile:
            throw CloudPublicLinkError.unsupportedFolder(
                L10n.t("Legacy Dropbox folder links (/sh/…) do not have a built-in anonymous archive download.")
            )

        case .file(let path):
            guard let direct = Self.userContentURL(rawURL: url, path: path) else {
                throw CloudPublicLinkError.invalidLink
            }
            let info = try await http.analyze(direct)
            if info.kind == .file {
                return link(
                    original: url,
                    direct: direct,
                    name: info.name.isEmpty ? L10n.t("Dropbox File") : info.name,
                    size: info.size,
                    metadata: info.metadata
                )
            }

            // usercontent вернул страницу: ссылка истекла/удалена или
            // предпросмотр — пробуем официальный dl=1.
            let html = try? await CloudPublicHTMLProbe(
                allowLoopbackForTesting: allowLoopbackForTesting
            ).fetch(info.finalURL)
            if let html, Self.isUnavailablePage(html) {
                throw CloudPublicLinkError.removed
            }
            guard let fallback = Self.directURL(rawURL: url, kind: kind, keepDownloadFlag: true) else {
                throw CloudPublicLinkError.removed
            }
            let fallbackInfo = try await http.analyze(fallback)
            if fallbackInfo.kind == .file {
                return link(
                    original: url,
                    direct: fallback,
                    name: fallbackInfo.name.isEmpty ? L10n.t("Dropbox File") : fallbackInfo.name,
                    size: fallbackInfo.size,
                    metadata: fallbackInfo.metadata
                )
            }
            if fallbackInfo.kind == .webPage {
                let fbHTML = try? await CloudPublicHTMLProbe(
                    allowLoopbackForTesting: allowLoopbackForTesting
                ).fetch(fallbackInfo.finalURL)
                if let fbHTML, Self.isUnavailablePage(fbHTML) {
                    throw CloudPublicLinkError.removed
                }
                return browserFallback(
                    original: url,
                    metadata: fallbackInfo.metadata,
                    reason: .confirmationRequired
                )
            }
            throw CloudPublicLinkError.removed

        case .zipFolder(let path):
            // Штатный механизм Dropbox: dl=1 на shared folder отдаёт ZIP всего
            // содержимого. rlkey сохраняется обязательно.
            guard let direct = Self.directURL(rawURL: url, kind: kind, keepDownloadFlag: true) else {
                throw CloudPublicLinkError.invalidLink
            }
            var components = URLComponents(url: direct, resolvingAgainstBaseURL: false)
            components?.path = path
            guard let zipURL = components?.url else {
                throw CloudPublicLinkError.invalidLink
            }
            let info = try await http.analyze(zipURL)
            if info.kind == .file {
                let name = info.name.isEmpty
                    ? L10n.t("Dropbox Folder.zip")
                    : PublicURLPolicy.safeLocalName(info.name)
                var meta = info.metadata
                meta["folderZip"] = "true"
                meta["cloudProvider"] = providerID.rawValue
                return ResolvedLink(
                    providerID: providerID,
                    originalURL: url,
                    normalizedURL: url,
                    resourceType: .file,
                    name: name,
                    size: info.size,
                    metadata: meta,
                    availableActions: [.download],
                    payload: ["directURL": zipURL.absoluteString, "folderZip": "true"]
                )
            }
            if info.kind == .webPage {
                let fbHTML = try? await CloudPublicHTMLProbe(
                    allowLoopbackForTesting: allowLoopbackForTesting
                ).fetch(info.finalURL)
                if let fbHTML, Self.isUnavailablePage(fbHTML) {
                    throw CloudPublicLinkError.removed
                }
                return browserFallback(
                    original: url,
                    metadata: info.metadata,
                    reason: .confirmationRequired
                )
            }
            throw CloudPublicLinkError.removed
        }
    }

    static func isUnavailablePage(_ html: String) -> Bool {
        let lowered = html.lowercased()
        return lowered.contains("link is not available")
            || lowered.contains("file has been deleted")
            || lowered.contains("link you followed has expired")
    }

    private func browserFallback(
        original: URL,
        metadata: [String: String],
        reason: CloudBrowserRequiredReason
    ) -> ResolvedLink {
        var meta = metadata
        meta["cloudProvider"] = providerID.rawValue
        meta["browserReason"] = reason.rawValue
        meta["browserMessage"] = CloudLinkErrorClassifier.defaultBrowserGuidance
        return ResolvedLink(
            providerID: providerID,
            originalURL: original,
            normalizedURL: original,
            resourceType: .webPage,
            name: L10n.t("Dropbox Page"),
            size: nil,
            metadata: meta,
            availableActions: [],
            payload: ["kind": "webPage", "browserReason": reason.rawValue]
        )
    }

    private func link(
        original: URL,
        direct: URL,
        name: String,
        size: Int64?,
        metadata: [String: String]
    ) -> ResolvedLink {
        var meta = metadata
        meta["cloudProvider"] = providerID.rawValue
        return ResolvedLink(
            providerID: providerID,
            originalURL: original,
            normalizedURL: original,
            resourceType: .file,
            name: PublicURLPolicy.safeLocalName(name),
            size: size,
            metadata: meta,
            availableActions: [.download],
            payload: ["directURL": direct.absoluteString]
        )
    }
}

// MARK: - OneDrive

/// Публичные ссылки OneDrive/Microsoft без OAuth.
///
/// Поддерживаемые форматы:
/// - `1drv.ms/{short}` — короткая ссылка (разворачивается редиректами)
/// - `onedrive.live.com/...` (`download?resid=…&authkey=…`, `redir`)
/// - `*.sharepoint.com/:u:/p/…` — анонимные бизнес-ссылки на файлы
///
/// Graph Shares API (`/shares/{id}/driveItem`) НЕ используется: он требует
/// OAuth Bearer даже для анонимных ссылок. Доступ анонимно проверяется
/// цепочкой редиректов (каждый хоп — SSRF-проверка) и ответом: файл
/// отдаётся attachment/octet-stream. Папки: без авторизации стабильного
/// механизма нет — понятное ограничение.
struct OneDrivePublicResolver: LinkResolver {
    let providerID: ProviderID = .oneDrive

    private let http: HTTPResolver
    private let htmlProbe: CloudPublicHTMLProbe
    private let allowLoopbackForTesting: Bool

    init(
        http: HTTPResolver = HTTPResolver(),
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) {
        self.http = http
        self.htmlProbe = CloudPublicHTMLProbe(allowLoopbackForTesting: allowLoopbackForTesting)
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    func canResolve(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "1drv.ms" || host == "onedrive.live.com" {
            return true
        }
        // Анонимные бизнес-ссылки: .../:u:/p/...
        if host.hasSuffix("sharepoint.com"), url.path.contains("/:u:/") {
            return true
        }
        return false
    }

    func normalize(_ url: URL) throws -> URL {
        try HTTPURLPolicy.normalizedURL(
            from: url.absoluteString,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        // Папочные маркеры: старый web-интерфейс требует сессию; API — авторизацию.
        let segments = url.path.split(separator: "/").map(String.init)
        if url.host?.lowercased() == "onedrive.live.com",
           segments.contains("folders"),
           !url.path.lowercased().contains("download") {
            throw CloudPublicLinkError.unsupportedFolder(
                L10n.t("Public OneDrive folders can only be downloaded through Microsoft's web interface with an active session.")
            )
        }

        let info = try await http.analyze(url)
        if info.kind == .file {
            var meta = info.metadata
            meta["cloudProvider"] = providerID.rawValue
            return ResolvedLink(
                providerID: providerID,
                originalURL: url,
                normalizedURL: url,
                resourceType: .file,
                name: PublicURLPolicy.safeLocalName(info.name.isEmpty ? L10n.t("OneDrive File") : info.name),
                size: info.size,
                metadata: meta,
                availableActions: [.download],
                payload: ["directURL": url.absoluteString]
            )
        }

        // HTML: страница входа Microsoft, ошибка доступа или предпросмотр.
        let html = try await htmlProbe.fetch(info.finalURL)
        let lowered = html.lowercased()
        if lowered.contains("login.microsoftonline.com")
            || lowered.contains("sign in to your account")
            || lowered.contains("войти в учетную запись")
            || lowered.contains("sign in") {
            throw CloudPublicLinkError.authorizationRequired
        }
        if lowered.contains("item might not exist")
            || lowered.contains("was deleted")
            || lowered.contains("not available")
            || lowered.contains("удалён") {
            throw CloudPublicLinkError.removed
        }

        // Страница предпросмотра: предложить открыть во встроенном браузере.
        var meta = info.metadata
        meta["cloudProvider"] = providerID.rawValue
        meta["browserReason"] = CloudBrowserRequiredReason.webPage.rawValue
        meta["browserMessage"] = CloudLinkErrorClassifier.defaultBrowserGuidance
        return ResolvedLink(
            providerID: providerID,
            originalURL: url,
            normalizedURL: url,
            resourceType: .webPage,
            name: L10n.t("OneDrive Page"),
            size: nil,
            metadata: meta,
            availableActions: [],
            payload: ["kind": "webPage", "browserReason": CloudBrowserRequiredReason.webPage.rawValue]
        )
    }
}
