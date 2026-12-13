import Foundation

/// Выбор темы оформления приложения (хранится в настройках).
enum AppThemePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: L10n.t("theme.system", default: "System")
        case .light: L10n.t("Light")
        case .dark: L10n.t("Dark")
        }
    }
}

/// Экран приложения в Bento-навигации (главный экран + внутренние экраны с кнопкой «Назад»).
enum AppRoute: Hashable, Sendable {
    case home
    case storages
    case localFiles
    case storage(UUID)
    case activeDownloads
    case completedDownloads
    case share
    case addStorage
    case settings

    var defaultTitle: String {
        switch self {
        case .home: "DownDone"
        case .storages: L10n.t("Storages")
        case .localFiles: L10n.t("Local files")
        case .storage: L10n.t("Storage")
        case .activeDownloads: L10n.t("Active Downloads")
        case .completedDownloads: L10n.t("Completed")
        case .share: L10n.t("Share")
        case .addStorage: L10n.t("Add Storage")
        case .settings: L10n.t("Settings")
        }
    }

    var isStorage: Bool {
        if case .storage = self { return true }
        return false
    }
}
