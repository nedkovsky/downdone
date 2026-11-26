import Foundation

/// Платформенная абстракция путей хранения.
///
/// macOS: `~/Library/Application Support` и временный каталог пользователя.
/// Windows (будущее): `AppData` и `GetTempPath`.
protocol ApplicationPathsProvider: Sendable {
    func applicationSupportDirectory() throws -> URL
    func temporaryDirectory() -> URL
}

/// Каталог данных приложения: `~/Library/Application Support/DownDone`.
/// Older data locations are migrated safely once when the directory is resolved.
struct MacOSApplicationPaths: ApplicationPathsProvider {
    func applicationSupportDirectory() throws -> URL {
        try SecureFiles.applicationSupportDirectory()
    }

    func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
    }
}

/// Единая точка доступа к каталогу данных для всех хранилищ.
/// Заменяет дублированный фолбэк `temporaryDirectory + "DownDone"`
/// в AppAccountStore, DownloadHistoryStore и RcloneRuntimeSession.
enum ApplicationPaths {
    static let provider: any ApplicationPathsProvider = MacOSApplicationPaths()

    /// Каталог данных приложения: Application Support, при недоступности — tmp.
    static func dataDirectory() -> URL {
        (try? provider.applicationSupportDirectory())
            ?? provider.temporaryDirectory()
                .appendingPathComponent("DownDone", isDirectory: true)
    }
}
