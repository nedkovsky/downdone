import Foundation

protocol StorageBrowserAdapter: Sendable {
    var providerID: ProviderID { get }
    func list(connection: StorageConnection, path: String) async throws -> [StorageItem]
}

/// Универсальный адаптер rclone-просмотра для подключений приложения:
/// Яндекс Диск, Google Drive, Dropbox, OneDrive. Разделение по провайдеру
/// выполняет AccountManager через Account.providerID.
@MainActor
final class ProviderRcloneStorageAdapter: StorageBrowserAdapter {
    let providerID: ProviderID

    private let accountManager: AccountManager

    init(providerID: ProviderID, accountManager: AccountManager) {
        self.providerID = providerID
        self.accountManager = accountManager
    }

    func list(connection: StorageConnection, path: String) async throws -> [StorageItem] {
        guard let account = accountManager.account(forID: connection.configurationIdentifier) else {
            throw AccountError.accountNotFound
        }

        let service = try await accountManager.serviceAsync(forAccountID: account.id)
        let backendType = CloudProviderProfile.all
            .first(where: { $0.providerID == providerID })?.backendType ?? "yandex"
        let remote = RemoteConnection(name: account.remoteName, type: backendType)
        let files = try await service.listDirectory(remote: remote, path: path)

        return files.map { file in
            let relative = file.path.isEmpty ? file.name : file.path
            let itemPath = RcloneService.joinedRemotePath(parent: path, child: relative)
            return StorageItem(
                id: "\(connection.id.uuidString):\(itemPath)",
                name: file.name,
                path: itemPath,
                parentPath: path,
                type: file.isDir ? .folder : .file,
                size: file.isDir ? nil : file.size,
                modified: file.modTime,
                providerID: providerID,
                connectionID: connection.id,
                accountID: account.id,
                remoteName: account.remoteName,
                mimeType: file.mimeType,
                engineID: .rclone
            )
        }
    }
}

/// Адаптер существующего rclone-просмотра Яндекс Диска в универсальный StorageItem.
@MainActor
final class YandexRcloneStorageAdapter: StorageBrowserAdapter {
    let providerID: ProviderID = .yandexDisk

    private let accountManager: AccountManager

    init(accountManager: AccountManager) {
        self.accountManager = accountManager
    }

    func list(connection: StorageConnection, path: String) async throws -> [StorageItem] {
        guard let account = accountManager.account(forID: connection.configurationIdentifier) else {
            throw AccountError.accountNotFound
        }

        let service = try await accountManager.serviceAsync(forAccountID: account.id)
        let remote = RemoteConnection(name: account.remoteName, type: "yandex")
        let files = try await service.listDirectory(remote: remote, path: path)

        return files.map { file in
            let relative = file.path.isEmpty ? file.name : file.path
            let itemPath = RcloneService.joinedRemotePath(parent: path, child: relative)
            return StorageItem(
                id: "\(connection.id.uuidString):\(itemPath)",
                name: file.name,
                path: itemPath,
                parentPath: path,
                type: file.isDir ? .folder : .file,
                size: file.isDir ? nil : file.size,
                modified: file.modTime,
                providerID: providerID,
                connectionID: connection.id,
                accountID: account.id,
                remoteName: account.remoteName,
                mimeType: file.mimeType,
                engineID: .rclone
            )
        }
    }
}
