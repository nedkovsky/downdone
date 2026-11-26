import Foundation

/// OAuth-профиль облачного провайдера для подключения через встроенный rclone.
/// Авторизация выполняется командой `rclone authorize <backend> <base64 blob>`:
/// rclone открывает системный браузер, принимает loopback-callback
/// на 127.0.0.1:53682, проверяет state и печатает JSON-токен.
struct CloudProviderProfile: Sendable, Identifiable {
    let providerID: ProviderID
    /// Тип backend rclone для authorize и временного конфига.
    let backendType: String
    let displayName: String
    /// Проводник требует собственный OAuth-клиент пользователя.
    /// Google: встроенный client_id rclone выводится из эксплуатации в 2026.
    let requiresClientCredentials: Bool
    /// OneDrive: выбор типа диска (personal | business).
    let offersDriveTypeChoice: Bool
    /// Пользовательский интерфейс: поля, подсказки и ссылки на справку.
    let helpURL: URL?

    /// Пояснение для формы подключения.
    var summary: String {
        switch providerID {
        case .googleDrive:
            L10n.t("Browse and download Google Drive files. Requests the drive.readonly scope for downloading.")
        case .dropbox:
            L10n.t("Browse and download Dropbox files. Uses rclone's built-in OAuth client: no app registration required.")
        case .oneDrive:
            L10n.t("Browse and download OneDrive files (personal or business drive). Uses rclone's built-in OAuth client.")
        default:
            ""
        }
    }

    var clientCredentialsHint: String? {
        switch providerID {
        case .googleDrive:
            L10n.t("rclone's shared client_id for Google Drive is being retired in 2026, so connecting requires your own OAuth client. Create one using rclone's guide (~2 minutes): enable the Google Drive API, create a Desktop OAuth Client ID, and paste the values below. A “Testing” mode app works for personal use without Google verification.")
        default:
            nil
        }
    }

    static var googleDrive: CloudProviderProfile {
        CloudProviderProfile(
            providerID: .googleDrive,
            backendType: "drive",
            displayName: "Google Drive",
            requiresClientCredentials: true,
            offersDriveTypeChoice: false,
            helpURL: URL(string: "https://rclone.org/drive/#making-your-own-client-id")
        )
    }

    static var dropbox: CloudProviderProfile {
        CloudProviderProfile(
            providerID: .dropbox,
            backendType: "dropbox",
            displayName: "Dropbox",
            requiresClientCredentials: false,
            offersDriveTypeChoice: false,
            helpURL: nil
        )
    }

    static var oneDrive: CloudProviderProfile {
        CloudProviderProfile(
            providerID: .oneDrive,
            backendType: "onedrive",
            displayName: "OneDrive",
            requiresClientCredentials: false,
            offersDriveTypeChoice: true,
            helpURL: nil
        )
    }

    static var all: [CloudProviderProfile] { [.googleDrive, .dropbox, .oneDrive] }

    var id: ProviderID { providerID }

    /// Опции блоба авторизации: что rclone передаст провайдеру и что попадёт
    /// во временный конфиг. Scopes — минимально необходимые для чтения.
    func authorizeOptions(
        clientID: String?,
        clientSecret: String?,
        driveType: String?
    ) -> [String: String] {
        var options: [String: String] = [:]
        options["type"] = backendType
        switch providerID {
        case .googleDrive:
            // Минимальный scope для просмотра и скачивания.
            options["scope"] = "drive.readonly"
        case .dropbox:
            break
        case .oneDrive:
            options["drive_type"] = driveType == "business" ? "business" : "personal"
            // Read-only scopes из документации rclone (--onedrive-access-scopes).
            options["access_scopes"] = "Files.Read Files.Read.All Sites.Read.All offline_access"
        default:
            break
        }
        if let clientID, !clientID.isEmpty {
            options["client_id"] = clientID
        }
        if let clientSecret, !clientSecret.isEmpty {
            options["client_secret"] = clientSecret
        }
        return options
    }

    /// base64-блоб опций для `rclone authorize` (без «=»-паддинга:
    /// декодер rclone не принимает символы паддинга).
    func authorizeBlob(
        clientID: String?,
        clientSecret: String?,
        driveType: String?
    ) throws -> String {
        let options = authorizeOptions(
            clientID: clientID,
            clientSecret: clientSecret,
            driveType: driveType
        )
        guard JSONSerialization.isValidJSONObject(options),
              let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            throw CloudOAuthError.invalidConfiguration
        }
        return Data(json.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}
