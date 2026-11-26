import Foundation

/// Проверка наличия новой версии yt-dlp. Только информирование:
/// приложение не скачивает и не подменяет бинарник внутри подписанного
/// .app (это нарушило бы целостность подписи). Обновление выполняется
/// вручную по процедуре из README.
struct MediaComponentUpdater: Sendable {
    static let releasesAPI = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!

    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func checkYTDLP(installedVersion: String?) async -> String {
        var request = URLRequest(url: Self.releasesAPI)
        request.timeoutInterval = 15
        request.setValue("DownDone/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return L10n.t("Failed to check for updates: GitHub returned an error.")
            }
            guard data.count <= 1_000_000,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String,
                  !tag.isEmpty else {
                return L10n.t("Failed to check for updates: unexpected response from GitHub.")
            }
            guard let installedVersion, !installedVersion.isEmpty else {
                return L10n.f("Latest yt-dlp version: %@. Installed version is unknown.", tag)
            }
            if Self.compare(tag, installedVersion) == .orderedDescending {
                return L10n.f(
                    "A new yt-dlp version is available: %@ (installed %@). Update manually using the README instructions.",
                    tag,
                    installedVersion
                )
            }
            return L10n.f("yt-dlp is up to date (%@).", installedVersion)
        } catch {
            return L10n.f("Failed to check for updates: %@", error.localizedDescription)
        }
    }

    /// Сравнение датовых версий yt-dlp (2026.11.23): числовые компоненты.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let right = rhs.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let count = max(left.count, right.count)
        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
