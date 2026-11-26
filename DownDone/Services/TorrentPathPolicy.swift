import Foundation

/// Единая политика безопасных имён и путей для торрентов.
/// Имена нормализуются детерминированно: одно и то же имя при повторном
/// запуске даёт тот же путь, поэтому докачка не ломается.
enum TorrentPathPolicy {
    static let maxComponentBytes = 200
    static let maxPathDepth = 32

    struct ComponentResult {
        let value: String
        let changed: Bool
    }

    /// Проверяет исходный путь до нормализации. Возвращает причину отказа.
    static func validateRawPath(
        _ components: [String],
        allowEmptyForSingleFile: Bool
    ) throws {
        guard components.count <= maxPathDepth else {
            throw TorrentParseError.unsafePath(L10n.t("nesting is too deep"))
        }
        if components.isEmpty {
            guard allowEmptyForSingleFile else {
                throw TorrentParseError.invalidField("path")
            }
            return
        }
        for component in components {
            guard !component.isEmpty else {
                throw TorrentParseError.unsafePath(L10n.t("empty path component"))
            }
            guard component != ".", component != ".." else {
                throw TorrentParseError.unsafePath(component)
            }
            guard !component.hasPrefix("/") else {
                throw TorrentParseError.unsafePath(component)
            }
            guard !component.contains("/") else {
                throw TorrentParseError.unsafePath(component)
            }
            guard !component.contains("\\") else {
                throw TorrentParseError.unsafePath(component)
            }
            guard !component.contains("\0") else {
                throw TorrentParseError.unsafePath(L10n.t("NUL character in name"))
            }
            // Абсолютные и служебные пути Windows/macOS.
            guard !component.hasPrefix("~") else {
                throw TorrentParseError.unsafePath(component)
            }
            let scalars = component.unicodeScalars
            guard !scalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw TorrentParseError.unsafePath(L10n.t("control characters"))
            }
        }
    }

    /// Нормализует один компонент. Не бросает ошибку: опасные символы
    /// заменяются, длинные имена усекаются с сохранением хвоста-хеша.
    static func sanitizeComponent(_ raw: String, fallback: String) -> ComponentResult {
        var changed = false
        var value = raw.precomposedStringWithCanonicalMapping

        if value.isEmpty {
            return ComponentResult(value: fallback, changed: true)
        }

        // Замена разделителей путей и управляющих символов.
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar {
            case "/", "\\", ":":
                scalars.append("_")
                changed = true
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    scalars.append("_")
                    changed = true
                } else {
                    scalars.append(scalar)
                }
            }
        }
        value = String(scalars)

        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            return ComponentResult(value: fallback, changed: true)
        }

        // Точки в начале/конце и «.», «..» не должны трактоваться как
        // специальные элементы пути. Скрытые файлы (.gitignore) сохраняем.
        if value == "." || value == ".." {
            value = "_" + value
            changed = true
        }
        if value.hasPrefix("~") {
            value = "_" + value
            changed = true
        }

        if value.utf8.count > maxComponentBytes {
            let suffix = "-" + shortHash(raw)
            let limit = maxComponentBytes - suffix.utf8.count
            var truncated = ""
            var used = 0
            for character in value {
                let size = String(character).utf8.count
                if used + size > limit { break }
                truncated.append(character)
                used += size
            }
            value = (truncated.isEmpty ? fallback : truncated) + suffix
            changed = true
        }

        return ComponentResult(value: value, changed: changed)
    }

    static func safeRootName(_ raw: String) -> ComponentResult {
        sanitizeComponent(raw, fallback: "Torrent")
    }

    /// Исходное имя торрента должно быть безопасным одним компонентом:
    /// aria2 строит по нему control-файл.
    static func validateControlName(_ raw: String) throws {
        guard !raw.isEmpty, raw.utf8.count <= maxComponentBytes else {
            throw TorrentParseError.unsafePath(L10n.t("torrent name is empty or too long"))
        }
        guard raw != ".", raw != "..",
              !raw.hasPrefix("/"),
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains("\0") else {
            throw TorrentParseError.unsafePath(L10n.t("torrent name contains a path separator"))
        }
        let scalars = raw.unicodeScalars
        guard !scalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw TorrentParseError.unsafePath(L10n.t("torrent name contains control characters"))
        }
    }

    /// Строит план вывода и нормализованные метаданные.
    /// `rawFiles` содержит исходные компоненты пути и длины.
    static func makePlan(
        torrentName: String,
        controlName: String? = nil,
        rawFiles: [(components: [String], length: Int64)],
        isMultiFile: Bool
    ) throws -> (metadataName: String, files: [TorrentFile], plan: TorrentOutputPlan) {
        let control = controlName ?? torrentName
        try validateControlName(control)
        let root = safeRootName(torrentName)
        var warnings: [String] = []
        if root.changed {
            warnings.append(L10n.t("Torrent name was adjusted for safe saving."))
        }

        guard !rawFiles.isEmpty else { throw TorrentParseError.noFiles }

        var files: [TorrentFile] = []
        var relativePaths: [Int: String] = [:]
        var usedPaths = Set<String>()

        if !isMultiFile {
            guard rawFiles.count == 1 else {
                throw TorrentParseError.invalidField("files")
            }
            let file = rawFiles[0]
            // Для однофайлового торрента имя файла — имя торрента.
            let relative = root.value
            files.append(TorrentFile(index: 1, pathComponents: [], length: file.length))
            relativePaths[1] = relative
            usedPaths.insert(relative.lowercased())
        } else {
            for (offset, rawFile) in rawFiles.enumerated() {
                try validateRawPath(rawFile.components, allowEmptyForSingleFile: false)
                var sanitized: [String] = []
                var changed = false
                for (componentIndex, component) in rawFile.components.enumerated() {
                    let result = sanitizeComponent(
                        component,
                        fallback: "item-\(offset + 1)-\(componentIndex + 1)"
                    )
                    sanitized.append(result.value)
                    changed = changed || result.changed
                }
                if changed {
                    warnings.append(L10n.t("Some file names were adjusted for safe saving."))
                }

                var relative = ([root.value] + sanitized).joined(separator: "/")
                var candidate = relative
                var suffix = 2
                while usedPaths.contains(candidate.lowercased()) {
                    let base = sanitized.last ?? "file"
                    var parts = sanitized
                    parts[parts.count - 1] = disambiguate(base, suffix: suffix)
                    candidate = ([root.value] + parts).joined(separator: "/")
                    suffix += 1
                    if suffix > rawFiles.count + 10 {
                        throw TorrentParseError.unsafePath(L10n.t("name collision"))
                    }
                }
                if candidate != relative {
                    warnings.append(L10n.t("Duplicate file names found; a suffix was added."))
                    relative = candidate
                }
                usedPaths.insert(relative.lowercased())

                let index = offset + 1
                files.append(
                    TorrentFile(
                        index: index,
                        pathComponents: sanitized,
                        length: rawFile.length
                    )
                )
                relativePaths[index] = relative
            }
        }

        let uniqueWarnings = Array(Set(warnings)).sorted()
        return (
            root.value,
            files,
            TorrentOutputPlan(
                rootName: root.value,
                controlName: control,
                isDirectory: isMultiFile,
                relativePaths: relativePaths,
                warnings: uniqueWarnings
            )
        )
    }

    /// Проверяет, что относительный путь из плана остаётся внутри каталога
    /// назначения и не содержит опасных компонентов.
    static func validateRelativeOutputPath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/") else {
            throw TorrentParseError.unsafePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        try validateRawPath(components, allowEmptyForSingleFile: false)
    }

    static func disambiguate(_ name: String, suffix: Int) -> String {
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        if ext.isEmpty {
            return "\(base) (\(suffix))"
        }
        return "\(base) (\(suffix)).\(ext)"
    }

    private static func shortHash(_ value: String) -> String {
        let digest = InsecureSHA1.digest(Data(value.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
