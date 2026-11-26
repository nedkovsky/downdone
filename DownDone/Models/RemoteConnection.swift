import Foundation

/// A supported remote discovered in the user-owned rclone configuration.
struct RemoteConnection: Identifiable, Hashable, Sendable {
    /// Remote name without the trailing colon.
    let name: String
    /// Тип remote из конфигурации rclone, например `yandex`.
    let type: String

    var id: String { name }

    /// Remote name in rclone syntax, including the trailing colon.
    var rcloneName: String { "\(name):" }

    var displayName: String { rcloneName }

    var isYandex: Bool { type.caseInsensitiveCompare("yandex") == .orderedSame }
}
