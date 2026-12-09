import Foundation

/// Проверка связки AppModel + StorageBrowserViewModel + ConnectionsViewModel
/// без запуска графического интерфейса.
@main
struct VerifyAppModel {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let model = AppModel()
        await model.start()

        print("rclonePath: \(model.rclonePath ?? "nil")")
        print("rcloneVersion: \(model.rcloneVersion ?? "nil")")
        print("remotes: \(model.remotes.map(\.rcloneName))")
        print("remotesError: \(model.remotesError ?? "nil")")
        print("storages: \(model.storageConnections.map(\.displayName))")
        print("browser.connection: \(model.browser.connection?.displayName ?? "nil")")
        print("browser.remote: \(model.browser.remoteName ?? "nil")")
        print("browser.path: '\(model.browser.currentPath)'")
        print("browser.items: \(model.browser.items.map(\.name))")
        print("browser.error: \(model.browser.errorMessage ?? "nil")")

        check(model.isRcloneAvailable, "AppModel обнаружил rclone")
        check(model.isAria2Available, "AppModel обнаружил aria2")
        check(model.remotes.contains(where: { $0.isYandex }), "AppModel получил YD:")
        check(!model.storageConnections.isEmpty, "подключения преобразованы в универсальные хранилища")
        check(model.selectedConnection != nil, "выбрано хранилище для просмотра")
        check(model.browser.connection != nil, "у выбранного хранилища есть собственный браузер")
        check(model.browser.remoteName != nil, "выбрано подключение для просмотра")
        check(!model.browser.items.isEmpty, "GUI-модель загрузила содержимое корня")
        check(model.browser.errorMessage == nil, "нет ошибки при загрузке корня")
        check(!model.browser.breadcrumbs.isEmpty, "построен текущий путь")

        if let connection = model.selectedConnection {
            check(
                model.selection == .storage(connection.id),
                "стартовый раздел — выбранное хранилище"
            )
            check(
                model.browser.connection?.id == connection.id,
                "браузер привязан к выбранному подключению"
            )
        }

        if let directory = model.browser.items.first(where: \.isDirectory) {
            await model.browser.open(directory)
            print("После открытия «\(directory.name)»: items=\(model.browser.items.count), path='\(model.browser.currentPath)'")
            check(model.browser.currentPath == directory.path, "открытие вложенной папки")
            check(model.browser.errorMessage == nil, "вложенная папка загружена без ошибки")
            check(model.browser.canGoBack, "доступна навигация назад")

            if let nestedDirectory = model.browser.items.first(where: \.isDirectory) {
                await model.browser.open(nestedDirectory)
                print("После открытия «\(nestedDirectory.name)»: items=\(model.browser.items.count), path='\(model.browser.currentPath)'")
                check(
                    model.browser.currentPath == nestedDirectory.path,
                    "открытие папки второго уровня использует полный путь"
                )
                check(model.browser.errorMessage == nil, "папка второго уровня загружена без ошибки")

                await model.browser.goBack()
                check(
                    model.browser.currentPath == directory.path,
                    "«Назад» возвращает на предыдущий уровень"
                )
            }

            await model.browser.goBack()
            print("После «Назад»: items=\(model.browser.items.count), path='\(model.browser.currentPath)'")
            check(model.browser.currentPath.isEmpty, "кнопка «Назад» возвращает в корень")
        } else {
            check(false, "в корне есть папка для проверки перехода")
        }

        await model.browser.load(path: "__yandex_downloader_missing_\(UUID().uuidString)")
        print("Ошибка навигации: \(model.browser.errorMessage ?? "nil")")
        check(model.browser.errorMessage != nil, "ошибка отображается в модели интерфейса")

        await model.browser.goBack()
        await model.browser.refresh()
        print("После возврата и обновления: items=\(model.browser.items.count), path='\(model.browser.currentPath)'")
        check(model.browser.errorMessage == nil && !model.browser.items.isEmpty, "восстановление после ошибки")

        let connections = ConnectionsViewModel()
        let checkableAccounts = model.accountManager.accounts.filter { !$0.isDeletable }
        await connections.checkAll(
            accounts: checkableAccounts,
            using: model.accountManager
        )
        for account in checkableAccounts {
            print("Статус \(account.rcloneName): \(connections.status(for: account))")
            check(connections.status(for: account) == .success, "проверка подключения через UI-модель")
        }
        if checkableAccounts.count != model.accountManager.accounts.count {
            // Аккаунты приложения требуют Keychain; в harness-проверке без
            // интерактивного доступа к Keychain они проверяются отдельными
            // наборами (verify-7a/7a1) с mock-хранилищем.
            print("Пропущено аккаунтов приложения (требуют Keychain): " +
                  "\(model.accountManager.accounts.count - checkableAccounts.count)")
        }

        // Каждое хранилище получает отдельный экземпляр браузера.
        if let connection = model.selectedConnection {
            let firstBrowser = model.browser(for: connection)
            let secondBrowser = model.browser(for: connection)
            check(firstBrowser === secondBrowser, "браузер хранилища переиспользуется")
        }

        if let first = model.storageConnections.first,
           let second = model.storageConnections.dropFirst().first {
            let firstBrowser = model.browser(for: first)
            let secondBrowser = model.browser(for: second)
            check(firstBrowser !== secondBrowser, "у разных хранилищ разные браузеры")
            check(firstBrowser.connection?.id != secondBrowser.connection?.id, "состояния браузеров не смешиваются")
        }

        // Открытие .torrent из Finder/LaunchServices: лист загрузки должен
        // открыться, даже если приложение только что запустилось или скрыто.
        let torrent = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify-open-\(UUID().uuidString).torrent")
        FileManager.default.createFile(atPath: torrent.path, contents: Data(), attributes: nil)
        model.handleIncomingURLs([torrent])
        try? await Task.sleep(for: .milliseconds(400))
        print("После .torrent: showingLinkSheet=\(model.showingLinkSheet), seed=\(model.linkSheetSeedFileURL?.lastPathComponent ?? "nil")")
        check(model.showingLinkSheet, "открытие .torrent показывает лист загрузки")
        check(model.linkSheetSeedFileURL == torrent, "лист загрузки получает открытый .torrent")
        model.handleIncomingURLs([torrent])
        try? await Task.sleep(for: .milliseconds(250))
        check(model.linkSheetSeedFileURL == torrent, "повторное событие не теряет выбранный .torrent")
        model.showingLinkSheet = false
        try? await Task.sleep(for: .milliseconds(50))
        try? FileManager.default.removeItem(at: torrent)

        print(failures == 0 ? "ИТОГ: все проверки пройдены" : "ИТОГ: ошибок — \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
