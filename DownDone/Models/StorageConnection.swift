import CryptoKit
import Foundation

enum StorageConnectionType: String, Codable, Sendable {
    case rclone
    case appAccount
    case localFolder

    var title: String {
        switch self {
        case .rclone: "rclone"
        case .appAccount: L10n.t("OAuth token")
        case .localFolder: L10n.t("Folder")
        }
    }
}

enum StorageConnectionStatus: String, Codable, Sendable {
    case unknown
    case checking
    case available
    case unavailable
}

/// Универсальное подключение пользователя к провайдеру.
/// Account metadata and credentials remain bound to a stable connection ID.
struct StorageConnection: Identifiable, Hashable, Sendable {
    let id: UUID
    let providerID: ProviderID
    let displayName: String
    let remoteName: String?
    let type: StorageConnectionType
    let configurationIdentifier: String
    let createdAt: Date
    let status: StorageConnectionStatus

    init(
        id: UUID,
        providerID: ProviderID,
        displayName: String,
        remoteName: String?,
        type: StorageConnectionType,
        configurationIdentifier: String,
        createdAt: Date,
        status: StorageConnectionStatus = .unknown
    ) {
        self.id = id
        self.providerID = providerID
        self.displayName = displayName
        self.remoteName = remoteName
        self.type = type
        self.configurationIdentifier = configurationIdentifier
        self.createdAt = createdAt
        self.status = status
    }

    init(account: Account, providerID: ProviderID? = nil) {
        let connectionID: UUID
        if let appID = account.appAccountID {
            connectionID = appID
        } else {
            connectionID = Self.deterministicUUID(from: account.id)
        }

        let type: StorageConnectionType = switch account.source {
        case .rcloneConfig: .rclone
        case .oauthToken: .appAccount
        case .localFolder: .localFolder
        }
        self.init(
            id: connectionID,
            providerID: providerID ?? account.providerID,
            displayName: account.displayName,
            remoteName: account.source == .localFolder ? nil : account.remoteName,
            type: type,
            configurationIdentifier: account.id,
            createdAt: account.createdAt ?? .distantPast
        )
    }

    var subtitle: String {
        if let remoteName {
            return "\(remoteName):"
        }
        return type.title
    }

    // Compatibility namespace: changing it would invalidate existing connection IDs.
    private static func deterministicUUID(from value: String) -> UUID {
        let digest = SHA256.hash(data: Data(("yandex-downloader:\(value)").utf8))
        let bytes = Array(digest.prefix(16))
        let uuid = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
        return uuid
    }
}
