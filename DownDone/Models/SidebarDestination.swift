import Foundation

/// Структура сайдбара (этапы 9A.1/10.1). «Вставить» и «Torrent…» —
/// действия, а не разделы навигации: у них нет Destination и они не
/// получают состояние выбора.
enum SidebarLayout {
    static var downloadsSectionTitle: String { L10n.t("Downloads") }
    static var linkSectionTitle: String { L10n.t("Link") }
    static var storageSectionTitle: String { L10n.t("Storages") }

    static var insertTitle: String { L10n.t("Paste") }
    static let insertSystemImage = "link"
    static var insertAccessibilityLabel: String { L10n.t("Paste link") }
    static var insertHelp: String { L10n.t("Paste link from clipboard (⌘L)") }
    static let insertIsNavigationItem = false

    static let torrentTitle = "Torrent…"
    static let torrentSystemImage = "doc.badge.plus"
    static var torrentAccessibilityLabel: String { L10n.t("Open torrent file") }
    static var torrentHelp: String { L10n.t("Open local .torrent (⇧⌘O)") }
    static let torrentIsNavigationItem = false
}

/// Разделы окна. Хранилища адресуются стабильным идентификатором подключения,
/// поэтому переключение между ними не зависит от порядка списка аккаунтов.
enum SidebarDestination: Hashable, Identifiable {
    case activeDownloads
    case completedDownloads
    case share
    case storage(UUID)
    case addStorage
    case settings

    var id: String {
        switch self {
        case .activeDownloads: "active-downloads"
        case .completedDownloads: "completed-downloads"
        case .share: "share"
        case .storage(let id): "storage-\(id.uuidString)"
        case .addStorage: "add-storage"
        case .settings: "settings"
        }
    }

    var title: String {
        switch self {
        case .activeDownloads: L10n.t("Active")
        case .completedDownloads: L10n.t("Completed")
        case .share: L10n.t("Share")
        case .storage: L10n.t("Storage")
        case .addStorage: L10n.t("Add Storage")
        case .settings: L10n.t("Settings")
        }
    }

    var systemImage: String {
        switch self {
        case .activeDownloads: "arrow.down.circle"
        case .completedDownloads: "checkmark.circle"
        case .share: "square.and.arrow.up"
        case .storage: "externaldrive.fill"
        case .addStorage: "plus.circle"
        case .settings: "gearshape"
        }
    }

    var isStorage: Bool {
        if case .storage = self { return true }
        return false
    }
}
