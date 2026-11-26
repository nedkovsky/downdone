import AppKit
import Foundation

/// Извлечение URL из буфера обмена (этап 8).
///
/// Буфер читается только по явному действию пользователя (кнопка «Вставить»)
/// — фонового мониторинга нет. Поддерживаются `public.url` (URL, скопированный
/// из браузера) и обычный текст: строки обрезаются от пробелов и переносов,
/// берётся первый корректный HTTP/HTTPS URL. Из больших текстовых документов
/// ссылки не выкапываются: анализируется не больше `maxLines` строк, а
/// строка должна целиком выглядеть как URL.
enum LinkClipboardExtractor {
    /// Максимум строк, рассматриваемых как «возможные URL». Если строк
    /// больше — это, скорее всего, документ, и ссылки из него не извлекаются.
    static let maxLines = 5

    /// Читает системный буфер. Вызывается только после нажатия «Вставить».
    static func urlFromGeneralPasteboard() -> URL? {
        url(from: NSPasteboard.general)
    }

    /// Тестируемая версия: принимает произвольный pasteboard.
    static func url(from pasteboard: NSPasteboard) -> URL? {
        // 1. public.url — самый надёжный вариант (копирование из браузера).
        if let urlString = pasteboard.string(forType: .URL),
           let url = normalizedWebURL(from: urlString) {
            return url
        }

        // 2. Иногда URL записан как NSURL-объект.
        if let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [NSURL],
           let url = objects.lazy.compactMap({ item -> URL? in
               guard let absolute = item.absoluteString else { return nil }
               return normalizedWebURL(from: absolute)
           }).first {
            return url
        }

        // 3. Обычный текст: каждая строка целиком должна быть URL.
        guard let text = pasteboard.string(forType: .string) else {
            return nil
        }
        return urlFromText(text)
    }

    /// Разбирает обычный текст: обрезает пробелы/переносы, просматривает
    /// первые `maxLines` непустых строк, возвращает первый корректный URL.
    static func urlFromText(_ rawText: String) -> URL? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // Большой текст: не пытаемся извлекать ссылки из документа.
        guard lines.count <= maxLines else { return nil }

        for line in lines {
            if let url = normalizedWebURL(from: line) {
                return url
            }
        }
        return nil
    }

    /// Magnet-ссылка из буфера (этап 10). Возвращается исходная строка:
    /// окончательная проверка и очистка выполняются при анализе ссылки.
    static func torrentLinkFromGeneralPasteboard() -> String? {
        torrentLink(from: NSPasteboard.general)
    }

    static func torrentLink(from pasteboard: NSPasteboard) -> String? {
        let candidates: [String?] = [
            pasteboard.string(forType: .URL),
            pasteboard.string(forType: .string)
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if let magnet = torrentLinkFromText(candidate) {
                return magnet
            }
        }
        return nil
    }

    static func torrentLinkFromText(_ rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= TorrentMagnet.maxLength else {
            return nil
        }
        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count <= maxLines else { return nil }
        for line in lines where line.lowercased().hasPrefix("magnet:?") {
            // Распознаём magnet по префиксу: конкретная ошибка (нет xt,
            // btmh, некорректный hash) будет показана при анализе ссылки.
            guard line.utf8.count <= TorrentMagnet.maxLength else { continue }
            return line
        }
        return nil
    }

    /// Нормализует строку в HTTP/HTTPS URL или возвращает nil.
    /// Строка должна целиком быть URL (без «текста вокруг»), допускается
    /// отсутствие схемы у доменного имени (`example.com/file.zip`).
    static func normalizedWebURL(from raw: String) -> URL? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 16_384 else { return nil }

        // Строка не должна содержать пробелов внутри (это уже текст).
        if value.contains(where: { $0.isWhitespace }) {
            return nil
        }

        if !value.contains("://") {
            // Похоже на домен? Требуем хотя бы одну точку и точку не в конце.
            let hostPart = value.split(separator: "/", maxSplits: 1).first.map(String.init) ?? value
            guard hostPart.contains("."), !hostPart.hasSuffix("."), !hostPart.hasPrefix(".") else {
                return nil
            }
            value = "https://" + value
        }

        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased() else {
            return nil
        }
        if scheme == "downdone" {
            return P2PShareLink.isShareURL(url) ? url : nil
        }
        guard (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }
}
