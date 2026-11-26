import Foundation

/// Точка доступа к rclone через DependencyManager.
/// Приложение в первую очередь использует встроенный rclone из поставки
/// (Contents/Helpers/rclone); пользовательский и системный пути — резерв.
/// Список системных путей определён в MacOSDependencyLocator.
enum RcloneLocator {
    static var knownPaths: [String] {
        MacOSDependencyLocator().systemCandidatePaths(executableName: "rclone")
    }

    static let customPathDefaultsKey = "rcloneCustomPath"

    /// Кандидаты для ручного выбора при отсутствии встроенного компонента.
    static func candidates(customPath: String?) -> [String] {
        var paths: [String] = []
        if let customPath, !customPath.isEmpty {
            paths.append(customPath)
        }
        paths.append(contentsOf: knownPaths)

        var seen = Set<String>()
        return paths.filter { path in
            guard FileManager.default.isExecutableFile(atPath: path) else { return false }
            return seen.insert(path).inserted
        }
    }

    /// URL rclone: результат последней валидации DependencyManager,
    /// при её отсутствии — быстрое наличие/исполняемость без запуска процессов.
    static func currentExecutableURL() -> URL? {
        DependencyManager.shared.syncCandidateURL(for: .rclone)
    }

    static var knownPathsForDisplay: String {
        knownPaths.joined(separator: "\n")
    }
}
