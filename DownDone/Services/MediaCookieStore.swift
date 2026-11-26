import CryptoKit
import Darwin
import Foundation

/// Опциональные cookies в Netscape-формате (этап 9A, аудит 9A.1).
///
/// Правила:
/// - импорт только по явному выбору пользователя, без чтения браузеров;
/// - перед сохранением файл фильтруется по доменам выбранной платформы:
///   cookies посторонних сервисов в Keychain и yt-dlp не попадают;
/// - хранение в отдельном Keychain-сервисе, по одной записи на платформу;
/// - cookies никогда не попадают в историю, логи и метаданные заданий;
/// - на время процесса создаётся приватный файл 0600, который удаляется.
protocol MediaCookieProviding: Sendable {
    func cookies(for platform: MediaPlatform) throws -> String?
}

/// Учёт рабочих каталогов активных медиапроцессов. Нужен очистке при
/// запуске: cookies работающего yt-dlp нельзя удалять.
enum MediaWorkingDirectoryRegistry {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var active: [String: Int] = [:]
    }

    private static let storage = Storage()

    static func activate(_ directory: URL) {
        let key = directory.standardizedFileURL.path
        storage.lock.lock()
        storage.active[key, default: 0] += 1
        storage.lock.unlock()
    }

    static func deactivate(_ directory: URL) {
        let key = directory.standardizedFileURL.path
        storage.lock.lock()
        if let count = storage.active[key], count > 1 {
            storage.active[key] = count - 1
        } else {
            storage.active.removeValue(forKey: key)
        }
        storage.lock.unlock()
    }

    static func isActive(_ directory: URL) -> Bool {
        let key = directory.standardizedFileURL.path
        storage.lock.lock()
        defer { storage.lock.unlock() }
        return storage.active[key] != nil
    }
}

extension MediaPlatform {
    /// Домены, которым принадлежат cookies платформы. Совпадение — точное
    /// имя или поддомен с границей точки; строковый суффикс без границы
    /// (например, `evil-youtube.com`) не принимается.
    ///
    /// Список намеренно уже, чем «все домены компании»: чужие сервисы
    /// (Gmail/Google, Mail.ru и т. п.) не получают cookies пользователя.
    var cookieDomains: [String] {
        switch self {
        case .youtube, .youtubeShorts:
            ["youtube.com", "youtu.be", "youtube-nocookie.com"]
        case .instagram:
            ["instagram.com", "cdninstagram.com"]
        case .tiktok:
            ["tiktok.com", "tiktokv.com", "tiktokcdn.com"]
        case .x:
            ["x.com", "twitter.com", "twimg.com", "t.co"]
        case .facebook:
            ["facebook.com", "fb.com", "fb.watch", "fbcdn.net"]
        case .vimeo:
            ["vimeo.com", "vimeocdn.com"]
        case .vk:
            ["vk.com", "vk.ru", "vkvideo.ru", "userapi.com", "vk-cdn.net"]
        case .rutube:
            ["rutube.ru"]
        case .ok:
            ["ok.ru", "odnoklassniki.ru", "mycdn.me"]
        case .pinterest:
            ["pinterest.com", "pin.it", "pinimg.com"]
        }
    }
}

struct MediaCookieFilterResult: Sendable, Equatable {
    let text: String
    let accepted: Int
    let rejected: Int
}

struct MediaCookieStore: MediaCookieProviding, @unchecked Sendable {
    static let serviceName = "com.denbych.DownDone.media-cookies"
    static let maxBytes = 32 * 1024
    /// Файлы без PID (формат 9A) удаляются только после этого возраста:
    /// нельзя исключить, что процесс прошлого запуска ещё жив.
    static let legacyCookieAge: TimeInterval = 5 * 60

    private let store: any SecretStore
    private let defaults: UserDefaults?

    init(
        store: (any SecretStore)? = nil,
        defaults: UserDefaults? = .standard
    ) {
        self.store = store ?? KeychainStore(service: Self.serviceName, legacyService: nil)
        self.defaults = defaults
    }

    func cookies(for platform: MediaPlatform) throws -> String? {
        // Флаг существования не является секретом и позволяет не трогать
        // Keychain у пользователей, которые cookies не импортировали
        // (иначе возможен системный запрос доступа без необходимости).
        guard isEnabled(platform) else { return nil }
        let value = try store.readToken(for: Self.accountID(for: platform))
        guard let value, !value.isEmpty else {
            if defaults?.object(forKey: flagKey(platform)) != nil {
                defaults?.removeObject(forKey: flagKey(platform))
                MediaAuthContext.bump(for: platform)
            }
            return nil
        }
        // Защита от записей, сделанных до 9A.1: даже в Keychain могли
        // остаться cookies посторонних доменов. Фильтруем и при чтении.
        guard let filtered = try? Self.filter(value, for: platform),
              filtered.accepted > 0 else {
            return nil
        }
        return filtered.text
    }

    func save(cookies: String, for platform: MediaPlatform) throws {
        let filtered = try Self.filter(cookies, for: platform)
        try store.saveToken(filtered.text, for: Self.accountID(for: platform))
        defaults?.set(true, forKey: flagKey(platform))
        MediaAuthContext.bump(for: platform)
    }

    func delete(for platform: MediaPlatform) throws {
        try store.deleteToken(for: Self.accountID(for: platform))
        defaults?.removeObject(forKey: flagKey(platform))
        MediaAuthContext.bump(for: platform)
    }

    func hasCookies(for platform: MediaPlatform) -> Bool {
        guard isEnabled(platform) else { return false }
        guard let value = try? store.readToken(for: Self.accountID(for: platform)),
              !value.isEmpty else {
            return false
        }
        return (try? Self.filter(value, for: platform))?.accepted ?? 0 > 0
    }

    private func isEnabled(_ platform: MediaPlatform) -> Bool {
        defaults?.bool(forKey: flagKey(platform)) == true
    }

    private func flagKey(_ platform: MediaPlatform) -> String {
        "DownDone.mediaCookies.\(platform.rawValue)"
    }

    static func validate(_ raw: String) throws -> String {
        let normalized = normalize(raw)
        guard !normalized.contains("\u{0}") else {
            throw MediaError.cookiesInvalid(L10n.t("the file contains binary data."))
        }
        guard normalized.utf8.count <= maxBytes else {
            throw MediaError.cookiesInvalid(
                L10n.f("file exceeds %lld KB. Export cookies only for the required domain.", maxBytes / 1024)
            )
        }
        guard normalized.contains("Netscape HTTP Cookie File")
            || normalized.contains("HTTP Cookie File")
            || normalized.split(whereSeparator: \.isNewline).contains(where: {
                $0.split(separator: "\t").count >= 7
            }) else {
            throw MediaError.cookiesInvalid(
                L10n.t("expected Netscape cookies.txt format (7 tab-separated fields).")
            )
        }
        return normalized
    }

    /// Оставляет только cookies доменов платформы. Это не косметическая
    /// проверка: без неё экспорт «всех cookies браузера» передавал бы
    /// yt-dlp сессии посторонних сервисов.
    static func filter(
        _ raw: String,
        for platform: MediaPlatform
    ) throws -> MediaCookieFilterResult {
        let normalized = try validate(raw)
        var kept: [String] = []
        var accepted = 0
        var rejected = 0

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#") && !trimmed.hasPrefix("#HttpOnly_") {
                // Комментарии экспортёра не сохраняем: в них бывают пути
                // пользователя. Оставляем только корректный заголовок ниже.
                continue
            }

            var cookieLine = line
            let isHTTPOnly = line.hasPrefix("#HttpOnly_")
            if isHTTPOnly {
                cookieLine = String(line.dropFirst("#HttpOnly_".count))
            }

            let fields = cookieLine.split(
                separator: "\t",
                omittingEmptySubsequences: false
            )
            guard fields.count >= 7 else {
                rejected += 1
                continue
            }

            let domainField = String(fields[0])
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let includeSubdomains = String(fields[1])
                .trimmingCharacters(in: .whitespaces)
                .uppercased() == "TRUE"
            guard let host = normalizedCookieHost(domainField) else {
                rejected += 1
                continue
            }

            let matches = platform.cookieDomains.contains { allowed in
                hostMatches(
                    host,
                    allowedDomain: allowed,
                    includeSubdomains: includeSubdomains || domainField.hasPrefix(".")
                )
            }
            guard matches else {
                rejected += 1
                continue
            }

            kept.append((isHTTPOnly ? "#HttpOnly_" : "") + cookieLine)
            accepted += 1
        }

        guard accepted > 0 else {
            let domains = platform.cookieDomains.joined(separator: ", ")
            throw MediaError.cookiesInvalid(
                L10n.f(
                    "no cookies found in file for %@ domains (%@). Import an export created for this platform.",
                    platform.title,
                    domains
                )
            )
        }

        var text = "# Netscape HTTP Cookie File\n"
        text += kept.joined(separator: "\n")
        text += "\n"
        guard text.utf8.count <= maxBytes else {
            throw MediaError.cookiesInvalid(
                L10n.f("filtered file exceeds %lld KB.", maxBytes / 1024)
            )
        }
        return MediaCookieFilterResult(text: text, accepted: accepted, rejected: rejected)
    }

    private static func normalize(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func normalizedCookieHost(_ field: String) -> String? {
        var host = field
        while host.hasPrefix(".") {
            host.removeFirst()
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty, !host.contains("/"), !host.contains(" "),
              !host.contains("\t") else {
            return nil
        }
        return host
    }

    /// Точное совпадение либо поддомен с границей точки. `includeSubdomains`
    /// учитывает второй столбец Netscape, но безопасная граница проверяется
    /// всегда — суффикс без точки не принимается.
    private static func hostMatches(
        _ host: String,
        allowedDomain: String,
        includeSubdomains: Bool
    ) -> Bool {
        let allowed = allowedDomain.lowercased()
        if host == allowed { return true }
        guard includeSubdomains || host.hasSuffix("." + allowed) else {
            return false
        }
        return host.hasSuffix("." + allowed)
    }

    /// Пишет cookies во временный файл с правами 0600 внутри рабочего каталога.
    /// В имени есть PID: очистка при следующем запуске может отличить файл
    /// живого процесса от остатка аварийно завершённого.
    /// Вызывающий обязан удалить файл после процесса.
    static func writeTemporaryFile(
        cookies: String,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(
            "cookies-\(getpid())-\(UUID().uuidString).txt"
        )
        try SecureFiles.createPrivateFile(at: url, contents: Data(cookies.utf8))
        return url
    }

    /// Удаляет cookies-файлы, оставшиеся после успешных, ошибочных,
    /// отменённых и аварийно завершённых процессов.
    ///
    /// Не трогает:
    /// - каталоги активных медиапроцессов;
    /// - файлы процессов, которые ещё живы;
    /// - частичные медиафайлы (`.part`, `.ytdl`, готовые `source.*`);
    /// - пользовательские cookies вне каталога `media`.
    static func cleanupStaleTemporaryFiles(
        root: URL? = nil,
        now: Date = Date(),
        isProcessRunning: (pid_t) -> Bool = defaultProcessIsRunning,
        executableName: (pid_t) -> String? = defaultExecutableName
    ) {
        let mediaRoot = root
            ?? ApplicationPaths.dataDirectory().appendingPathComponent("media", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: mediaRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let helpers: Set<String> = ["yt-dlp", "ffmpeg", "ffprobe", "DownDone"]
        for directory in entries {
            guard MediaWorkingDirectoryRegistry.isActive(directory) == false else { continue }
            let directoryValues = try? directory.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            guard directoryValues?.isDirectory == true,
                  directoryValues?.isSymbolicLink != true else {
                continue
            }

            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            for file in files {
                guard let pid = cookieFileProcessID(file.lastPathComponent) else { continue }
                let values = try? file.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey, .isSymbolicLinkKey]
                )
                guard values?.isRegularFile == true,
                      values?.isSymbolicLink != true else {
                    continue
                }

                if pid == getpid() { continue }
                if pid > 0, isProcessRunning(pid) {
                    // Имя получить не удалось — консервативно считаем живой
                    // процесс возможным владельцем файла.
                    guard let name = executableName(pid) else { continue }
                    if helpers.contains(name) { continue }
                }

                if pid == 0 {
                    let modified = values?.contentModificationDate ?? .distantPast
                    guard now.timeIntervalSince(modified) >= legacyCookieAge else {
                        continue
                    }
                }

                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// `cookies-<pid>-<uuid>.txt` (9A.1) или `cookies-<uuid>.txt` (9A).
    /// Возвращает nil для любого другого файла, чтобы очистка никогда
    /// не удаляла медиаданные.
    static func cookieFileProcessID(_ name: String) -> pid_t? {
        guard name.hasPrefix("cookies-"), name.hasSuffix(".txt") else { return nil }
        let middle = String(name.dropFirst("cookies-".count).dropLast(".txt".count))
        if middle.count == 36, isUUID(middle) {
            return 0
        }
        guard let dash = middle.firstIndex(of: "-") else { return nil }
        let pidText = String(middle[..<dash])
        let uuidText = String(middle[middle.index(after: dash)...])
        guard let pid = pid_t(pidText), pid > 0, isUUID(uuidText) else { return nil }
        return pid
    }

    private static func isUUID(_ value: String) -> Bool {
        guard value.count == 36 else { return false }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5,
              parts.map(\.count) == [8, 4, 4, 4, 12] else {
            return false
        }
        return parts.allSatisfy { part in
            part.allSatisfy { $0.isHexDigit }
        }
    }

    private static func defaultProcessIsRunning(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func defaultExecutableName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).lastPathComponent
    }

    static func accountID(for platform: MediaPlatform) -> UUID {
        let digest = SHA256.hash(data: Data("down-done-media-cookies:\(platform.rawValue)".utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
