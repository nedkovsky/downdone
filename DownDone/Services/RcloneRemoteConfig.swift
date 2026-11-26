import Foundation

/// Потокобезопасный сбор обновлённой строки OAuth-токена из
/// tokenSynchronizer rclone-операции (используется preflight-refresh).
final class RefreshTokenCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func record(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        value = token
    }

    var latest: String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

enum RcloneRemoteConfigError: LocalizedError, Equatable {
    case invalidRemoteName
    case invalidToken
    case invalidOption(String)

    var errorDescription: String? {
        switch self {
        case .invalidRemoteName:
            L10n.t("Invalid remote name for temporary rclone configuration.")
        case .invalidToken:
            L10n.t("OAuth token is missing or has an invalid format.")
        case .invalidOption(let name):
            L10n.f("Invalid configuration option: %@.", name)
        }
    }
}

/// Описание одного remote для временной конфигурации rclone.
/// Используется облачными провайдерами (Google Drive, Dropbox, OneDrive):
/// метаданные и токен хранятся в Keychain, конфиг существует только
/// на время конкретной операции и удаляется после неё.
struct RcloneRemoteConfig: Sendable, Equatable {
    let providerID: ProviderID
    /// Имя секции remote в конфиге.
    let remoteName: String
    /// Тип backend rclone: drive | dropbox | onedrive.
    let backendType: String
    /// JSON-токен rclone (access_token/refresh_token/expiry).
    let tokenJSON: String
    /// Дополнительные опции секции (scope, drive_type, client_id…).
    let options: [String: String]

    static func == (lhs: RcloneRemoteConfig, rhs: RcloneRemoteConfig) -> Bool {
        lhs.providerID == rhs.providerID
            && lhs.remoteName == rhs.remoteName
            && lhs.backendType == rhs.backendType
            && lhs.tokenJSON == rhs.tokenJSON
            && lhs.options == rhs.options
    }

    /// INI-содержимое rclone.conf для этого remote.
    func configContents() throws -> String {
        let remote = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty,
              !remote.contains("["),
              !remote.contains("]"),
              !remote.contains(":"),
              !remote.contains("\n"),
              !remote.contains("\r") else {
            throw RcloneRemoteConfigError.invalidRemoteName
        }

        let token = tokenJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.hasPrefix("{") else {
            throw RcloneRemoteConfigError.invalidToken
        }

        var lines: [String] = []
        lines.append("[\(remote)]")
        lines.append("type = \(backendType)")
        for (key, value) in options.sorted(by: { $0.key < $1.key }) {
            let safeKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !safeKey.isEmpty,
                  !safeKey.contains("="),
                  !safeKey.contains("\n"),
                  !safeValue.contains("\n") else {
                throw RcloneRemoteConfigError.invalidOption(safeKey)
            }
            lines.append("\(safeKey) = \(safeValue)")
        }
        lines.append("token = \(token)")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Извлекает JSON-токен remote из содержимого rclone.conf.
    /// rclone перезаписывает `token = …` при обновлении refresh-токена,
    /// поэтому конфиг читается до удаления временного файла.
    static func tokenJSON(fromConfigContents contents: String, remoteName: String) -> String? {
        var inSection = false
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") && line.count > 2 {
                inSection = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces) == remoteName
                continue
            }
            guard inSection else { continue }
            if line.hasPrefix("token"),
               let separator = line.firstIndex(of: "=") {
                let value = String(line[line.index(after: separator)...])
                    .trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }
}

/// Учетные данные облачного аккаунта, хранящиеся одним элементом Keychain.
/// `token` — JSON rclone; `clientID`/`clientSecret` — только для Google Drive
/// (собственный OAuth-клиент пользователя, встроенный клиент rclone для
/// Google Drive выводится из эксплуатации в 2026 году).
struct CloudAccountCredentials: Sendable, Equatable {
    var tokenJSON: String
    var clientID: String?
    var clientSecret: String?
    /// Провайдер-специфичные опции конфига remote (drive_type OneDrive…).
    var options: [String: String]

    init(
        tokenJSON: String,
        clientID: String? = nil,
        clientSecret: String? = nil,
        options: [String: String] = [:]
    ) {
        self.tokenJSON = tokenJSON
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.options = options
    }

    func serialized() throws -> String {
        let object: [String: Any] = [
            "token": tokenJSON,
            "client_id": clientID ?? NSNull(),
            "client_secret": clientSecret ?? NSNull(),
            "options": options
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw RcloneRemoteConfigError.invalidToken
        }
        return json
    }

    static func deserialize(from serialized: String) throws -> CloudAccountCredentials {
        guard let data = serialized.data(using: .utf8),
              let rawObject = try? JSONSerialization.jsonObject(with: data),
              let object = rawObject as? [String: Any],
              let token = object["token"] as? String, !token.isEmpty else {
            throw RcloneRemoteConfigError.invalidToken
        }
        return CloudAccountCredentials(
            tokenJSON: token,
            clientID: object["client_id"] as? String,
            clientSecret: object["client_secret"] as? String,
            options: (object["options"] as? [String: String]) ?? [:]
        )
    }
}
