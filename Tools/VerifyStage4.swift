import Foundation

/// Проверки универсального слоя этапа 4 без сети и без запуска GUI.
@main
struct VerifyStage4 {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // MARK: - Provider registry

        let registry = ProviderRegistry()
        check(registry.allProviders.count == 8, "зарегистрированы Яндекс Диск, Google Drive, Dropbox, OneDrive, HTTP/HTTPS, медиаплатформы, BitTorrent и прямая передача P2P")
        check(registry.provider(for: .yandexDisk)?.displayName == "Yandex Disk", "провайдер Яндекса доступен по ID")
        check(registry.provider(for: .http)?.displayName == "HTTP/HTTPS", "HTTP-провайдер доступен по ID")
        check(registry.provider(for: .torrent)?.displayName == "BitTorrent", "BitTorrent-провайдер доступен по ID")
        check(registry.provider(for: .p2pShare)?.displayName == "Direct P2P Transfer", "P2P-провайдер доступен по ID")
        check(registry.resolver(for: URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!) == nil,
              "magnet не попадает в HTTPResolver")

        let provider = registry.provider(for: .yandexDisk)
        check(provider?.capabilities.contains(.browseFiles) == true, "провайдер умеет просматривать файлы")
        check(provider?.capabilities.contains(.publicLinks) == true, "провайдер поддерживает публичные ссылки")
        check(provider?.capabilities.contains(.folderDownload) == true, "провайдер поддерживает папки")

        // MARK: - Link resolver

        let resolver = YandexLinkResolver()
        check(
            resolver.canResolve(URL(string: "https://disk.yandex.ru/d/abc123")!),
            "ссылка /d/ определяется как Яндекс Диск"
        )
        check(
            resolver.canResolve(URL(string: "https://yadi.sk/i/abc123")!),
            "короткая ссылка /i/ определяется как Яндекс Диск"
        )
        check(
            !resolver.canResolve(URL(string: "https://example.com/file.zip")!),
            "сторонняя ссылка не определяется как Яндекс Диск"
        )
        check(
            !resolver.canResolve(URL(string: "https://disk.yandex.ru/folder/abc")!),
            "непубличный путь Яндекса отклоняется"
        )

        let normalized = try? resolver.normalize(URL(string: "disk.yandex.ru/d/abc123?foo=bar#fragment")!)
        check(
            normalized?.absoluteString == "https://disk.yandex.ru/d/abc123",
            "ссылка нормализуется без схемы, query и fragment"
        )

        check(
            registry.resolver(for: URL(string: "https://disk.yandex.ru/d/abc123")!) != nil,
            "реестр находит resolver по ссылке"
        )
        check(
            registry.resolver(for: URL(string: "file:///tmp/file.zip")!) == nil,
            "реестр не находит resolver для чужой ссылки"
        )

        do {
            let unsupported = try await registry.resolve(URL(string: "file:///tmp/file.zip")!)
            check(unsupported == nil, "неподдерживаемая ссылка не даёт ResolvedLink")
        } catch {
            check(false, "неподдерживаемая ссылка не должна выбрасывать ошибку: \(error)")
        }

        let unsupportedProvider = registry.provider(for: URL(string: "file:///tmp/file.zip")!)
        check(unsupportedProvider == nil, "неподдерживаемая ссылка не получает провайдера")

        // MARK: - Storage connections

        let remoteAccount = Account(remote: RemoteConnection(name: "YD", type: "yandex"))
        let remoteConnection = StorageConnection(account: remoteAccount)
        check(remoteConnection.providerID == .yandexDisk, "rclone-аккаунт становится подключением Яндекса")
        check(remoteConnection.type == .rclone, "rclone-аккаунт сохраняет тип подключения")
        check(remoteConnection.remoteName == "YD", "rclone-подключение знает remote")
        check(
            remoteConnection.id == StorageConnection(account: remoteAccount).id,
            "ID rclone-подключения стабилен"
        )

        let appRecord = AppAccountRecord(
            id: UUID(),
            displayName: "Тестовый аккаунт",
            remoteName: "YD_Test",
            createdAt: Date()
        )
        let appAccount = Account(record: appRecord)
        let appConnection = StorageConnection(account: appAccount)
        check(appConnection.id == appRecord.id, "ID аккаунта приложения стабилен")
        check(appConnection.type == .appAccount, "аккаунт приложения помечен как OAuth-подключение")
        check(appConnection.displayName == appRecord.displayName, "подпись подключения сохраняется")

        check(
            StorageConnection(account: remoteAccount) != appConnection,
            "разные аккаунты дают разные подключения"
        )

        // MARK: - Universal job defaults

        let rcloneJob = DownloadJob(
            accountID: remoteAccount.id,
            remoteName: "YD",
            sourcePath: "file.bin",
            name: "file.bin",
            isDirectory: false,
            destinationURL: URL(fileURLWithPath: "/tmp/file.bin"),
            expectedSize: 10,
            allowOverwrite: false
        )
        check(rcloneJob.providerID == .yandexDisk, "rclone-задание по умолчанию использует Яндекс Диск")
        check(rcloneJob.engineID == .rclone, "rclone-задание получает rclone-движок")
        check(rcloneJob.resourceType == .file, "файл получает тип file")
        check(!rcloneJob.isPublic, "rclone-задание не считается публичным")

        let folderJob = DownloadJob(
            accountID: remoteAccount.id,
            remoteName: "YD",
            sourcePath: "folder",
            name: "folder",
            isDirectory: true,
            destinationURL: URL(fileURLWithPath: "/tmp/folder"),
            expectedSize: nil,
            allowOverwrite: true
        )
        check(folderJob.resourceType == .folder, "папка получает тип folder")
        check(folderJob.engineID == .rclone, "папка использует rclone")

        let publicJob = DownloadJob(
            accountID: "public",
            remoteName: "",
            publicKey: "https://disk.yandex.ru/d/abc123",
            sourcePath: "/file.bin",
            name: "file.bin",
            isDirectory: false,
            destinationURL: URL(fileURLWithPath: "/tmp/public.bin"),
            expectedSize: 10,
            allowOverwrite: false
        )
        check(publicJob.providerID == .yandexDisk, "публичное задание знает провайдера")
        check(publicJob.engineID == .publicHTTP, "публичное задание получает HTTP-движок")
        check(publicJob.isPublic, "публичное задание помечено как публичное")
        check(publicJob.accountDisplayName == "Public link", "публичное задание не показывает remote")

        // MARK: - History schema

        check(PersistedDownloadJob.currentSchemaVersion == 4, "текущая схема истории — версия 4")
        check(AppAccountRecord.currentSchemaVersion == 2, "текущая схема аккаунтов — версия 2")

        print(failures == 0 ? "ИТОГ: все проверки пройдены" : "ИТОГ: ошибок — \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
