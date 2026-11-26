import Foundation

/// Платформенный поиск компонентов, установленных в системе.
/// Используется как последний приоритет DependencyManager:
/// сначала встроенный компонент, затем выбранный пользователем.
///
/// macOS: стандартные пути Homebrew/MacPorts.
/// Windows (будущее): Program Files, winget-ссылки.
protocol DependencyLocating: Sendable {
    func systemCandidatePaths(executableName: String) -> [String]
}

struct MacOSDependencyLocator: DependencyLocating {
    func systemCandidatePaths(executableName: String) -> [String] {
        switch executableName {
        case "rclone":
            return [
                "/opt/homebrew/bin/rclone",
                "/usr/local/bin/rclone"
            ]
        case "aria2c":
            return [
                "/opt/homebrew/bin/aria2c",
                "/usr/local/bin/aria2c",
                "/opt/local/bin/aria2c",
                "/usr/bin/aria2c"
            ]
        default:
            return []
        }
    }
}
