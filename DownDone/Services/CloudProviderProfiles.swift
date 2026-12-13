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
    /// Google: подключение использует собственный Desktop OAuth client пользователя.
    let requiresClientCredentials: Bool
    /// OneDrive: выбор типа диска (personal | business).
    let offersDriveTypeChoice: Bool
    /// Пользовательский интерфейс: поля, подсказки и ссылки на справку.
    let helpURL: URL?

    /// Пояснение для формы подключения.
    var summary: String {
        switch providerID {
        case .googleDrive:
            L10n.t("Browse, download, and upload Google Drive files. Requests the drive scope for read/write access.")
        case .dropbox:
            L10n.t("Browse, download, and upload Dropbox files. Uses rclone's built-in OAuth client: no app registration required.")
        case .oneDrive:
            L10n.t("Browse, download, and upload OneDrive files (personal or business drive). Uses rclone's built-in OAuth client.")
        default:
            ""
        }
    }

    var clientCredentialsHint: String? {
        switch providerID {
        case .googleDrive:
            L10n.t("Use your own Desktop OAuth client. Google's Personal mode is limited to the project creator; public clients may require verification.")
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

    var permissionsURL: URL {
        switch providerID {
        case .googleDrive: URL(string: "https://myaccount.google.com/connections")!
        case .dropbox: URL(string: "https://www.dropbox.com/account/connected_apps")!
        case .oneDrive: URL(string: "https://account.live.com/consent/Manage")!
        default: LegalLinks.privacy
        }
    }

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
            // Read/write scope. Existing read-only tokens keep their stored
            // `drive.readonly` option and are never treated as upgraded.
            options["scope"] = "drive"
        case .dropbox:
            break
        case .oneDrive:
            options["drive_type"] = driveType == "business" ? "business" : "personal"
            // Write-capable scopes: browsing, downloads, and uploads.
            options["access_scopes"] = "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access"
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

enum LegalLinks {
    static let privacy = URL(string: "https://dd.denbych.com/privacy")!
    static let trademarks = URL(string: "https://dd.denbych.com/trademarks")!
    static let microsoftWorkApps = URL(string: "https://myapps.microsoft.com/")!
    static let googleVerification = URL(string: "https://support.google.com/cloud/answer/13464323")!
}

enum ProjectLinks {
    static let website = URL(string: "https://dd.denbych.com")!
    static let repository = URL(string: "https://github.com/nedkovsky/downdone")!
    static let author = URL(string: "https://denbych.com")!
}
