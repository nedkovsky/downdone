import Foundation

/// Поведение при закрытии главного окна. Хранится в моделях, потому что
/// значение читают и AppModel, и AppTrayController, и настройки.
enum CloseBehavior: String, CaseIterable, Identifiable, Sendable {
    case ask = "ask"
    case minimizeToTray = "minimizeToTray"
    case quit = "quit"

    static let defaultsKey = "DownDone.closeBehavior"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask: L10n.t("Ask every time")
        case .minimizeToTray: L10n.t("Hide to menu bar")
        case .quit: L10n.t("Quit")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> CloseBehavior {
        defaults.string(forKey: defaultsKey)
            .flatMap(Self.init(rawValue:)) ?? .ask
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}
