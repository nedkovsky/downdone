import Foundation

enum AccountSource: String, Codable, Sendable {
    case rcloneConfig
    case oauthToken
    case localFolder

    var title: String {
        switch self {
        case .rcloneConfig: "rclone"
        case .oauthToken: L10n.t("OAuth token")
        case .localFolder: "iCloud Drive"
        }
    }

    var detail: String {
        switch self {
        case .rcloneConfig: L10n.t("Existing rclone connection")
        case .oauthToken: L10n.t("Created in app")
        case .localFolder: L10n.t("Folder")
        }
    }
}

/// Единое подключение в списке: либо существующий remote rclone, либо аккаунт приложения.
struct Account: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let remoteName: String
    let source: AccountSource
    let appAccountID: UUID?
    let createdAt: Date?
    let providerID: ProviderID
    let folderURL: URL?

    var rcloneName: String { "\(remoteName):" }

    var isDeletable: Bool {
        source != .rcloneConfig
    }

    var isExistingRclone: Bool {
        source == .rcloneConfig
    }

    init(remote: RemoteConnection) {
        self.id = "rclone:\(remote.name)"
        self.displayName = remote.name
        self.remoteName = remote.name
        self.source = .rcloneConfig
        self.appAccountID = nil
        self.createdAt = nil
        self.providerID = .yandexDisk
        self.folderURL = nil
    }

    init(record: AppAccountRecord) {
        self.id = "app:\(record.id.uuidString)"
        self.displayName = record.displayName
        self.remoteName = record.remoteName
        self.source = record.providerID == .iCloudDrive ? .localFolder : .oauthToken
        self.appAccountID = record.id
        self.createdAt = record.createdAt
        self.providerID = record.providerID
        self.folderURL = record.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}

/// Метаданные аккаунта приложения. Токен здесь отсутствует.
struct AppAccountRecord: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var displayName: String
    var remoteName: String
    let createdAt: Date
    let providerID: ProviderID
    let schemaVersion: Int
    var folderPath: String?

    static let currentSchemaVersion = 2

    private enum CodingKeys: String, CodingKey {
        case id, displayName, remoteName, createdAt, providerID, schemaVersion, folderPath
    }

    init(
        id: UUID,
        displayName: String,
        remoteName: String,
        createdAt: Date,
        providerID: ProviderID = .yandexDisk,
        schemaVersion: Int = AppAccountRecord.currentSchemaVersion,
        folderPath: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.remoteName = remoteName
        self.createdAt = createdAt
        self.providerID = providerID
        self.schemaVersion = schemaVersion
        self.folderPath = folderPath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        remoteName = try container.decode(String.self, forKey: .remoteName)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        providerID = try container.decodeIfPresent(ProviderID.self, forKey: .providerID) ?? .yandexDisk
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        folderPath = try container.decodeIfPresent(String.self, forKey: .folderPath)
    }
}

enum AccountError: LocalizedError, Equatable {
    case rcloneUnavailable
    case accountNotFound
    case tokenMissing
    case invalidToken
    case invalidName
    case invalidRemoteName
    case notDeletable
    case clientCredentialsMissing(String)
    case credentialStore(String)
    case metadataStore(String)
    case deletionBlocked

    var errorDescription: String? {
        switch self {
        case .rcloneUnavailable:
            L10n.t("rclone not found. Specify the executable path in Settings.")
        case .accountNotFound:
            L10n.t("Connection not found.")
        case .tokenMissing:
            L10n.t("OAuth token for this connection is missing from Keychain.")
        case .invalidToken:
            L10n.t("OAuth token is empty or has an invalid format.")
        case .invalidName:
            L10n.t("Enter a connection name.")
        case .invalidRemoteName:
            L10n.t("Failed to generate an rclone remote name.")
        case .notDeletable:
            L10n.t("Existing rclone connections cannot be deleted from the app.")
        case .clientCredentialsMissing(let provider):
            L10n.f("%@ requires your own OAuth Client ID and Client Secret. Create them using the link in the form or reconnect an existing connection.", provider)
        case .credentialStore(let details):
            L10n.f("Keychain error: %@", details)
        case .metadataStore(let details):
            L10n.f("Failed to save connection data: %@", details)
        case .deletionBlocked:
            L10n.t("Cannot delete a connection while it has active or queued downloads.")
        }
    }
}
