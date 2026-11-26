import Foundation

/// Получает drive_id для OneDrive через Microsoft Graph API.
/// rclone требует оба поля (drive_id + drive_type) для создания файловой
/// системы; OAuth-токен сам по себе не содержит drive_id.
struct OneDriveDriveInfo: Sendable, Equatable {
    let driveID: String
    let driveType: String
    let name: String?

    /// Извлекает access_token из JSON-токена rclone.
    static func accessToken(fromTokenJSON tokenJSON: String) -> String? {
        guard let data = tokenJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = object["access_token"] as? String, !accessToken.isEmpty else {
            return nil
        }
        return accessToken
    }

    /// Запрашивает /me/drive через Graph API — дефолтный диска пользователя.
    /// Scope Files.Read уже включён в авторизацию DownDone.
    /// Печатает диагностику при отказе (возвращается понятная ошибка).
    static func fetch(accessToken: String) async throws -> OneDriveDriveInfo {
        guard let url = URL(string: "https://graph.microsoft.com/v1.0/me/drive") else {
            throw CloudPublicLinkError.resolveFailed(L10n.t("Invalid Graph API URL"))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudPublicLinkError.resolveFailed(L10n.t("Graph API did not respond"))
        }
        guard http.statusCode == 200 else {
            let body = String(decoding: data, as: UTF8.self)
            let diagnostic = body.count > 300 ? String(body.prefix(300)) + "…" : body
            throw CloudPublicLinkError.resolveFailed(
                "Graph API \(http.statusCode): \(diagnostic)"
            )
        }

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let driveID = object["id"] as? String, !driveID.isEmpty else {
            throw CloudPublicLinkError.resolveFailed(
                L10n.t("Graph API response does not contain drive_id")
            )
        }

        let driveTypeRaw = object["driveType"] as? String ?? "personal"
        let owner = object["owner"] as? [String: Any]
        let ownerUser = owner?["user"] as? [String: Any]
        let name = (object["name"] as? String) ?? (ownerUser?["displayName"] as? String)
        _ = name

        return OneDriveDriveInfo(
            driveID: driveID,
            driveType: driveTypeRaw == "business" ? "business" : "personal",
            name: name
        )
    }
}
