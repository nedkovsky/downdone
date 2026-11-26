import Foundation

/// Автономная проверка сервисного слоя без запуска GUI.
/// Компилируется вместе с файлами Models/Services.
@main
struct VerifyRclone {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let sampleConfig = """
        # Redacted by rclone
        [YD]
        type = yandex
        token = {"access_token":"XXX","refresh_token":"XXX"}
        client_secret = XXX
        [Other]
        type = drive
        token = XXX
        """
        let parsedTypes = RcloneService.parseRemoteTypes(fromRedactedConfig: sampleConfig)
        check(parsedTypes["YD"] == "yandex", "парсер redacted-конфига определяет type")
        check(parsedTypes["Other"] == "drive", "парсер redacted-конфига видит другие remote")
        check(parsedTypes.count == 2, "парсер redacted-конфига игнорирует секреты и служебные строки")

        let customPath = ProcessInfo.processInfo.environment["RCLONE_CUSTOM_PATH"]
        let candidates = RcloneLocator.candidates(customPath: customPath)
        print("Кандидаты rclone: \(candidates)")
        check(!candidates.isEmpty, "обнаружение rclone")

        guard let executablePath = candidates.first else {
            print("Нечего проверять: rclone не найден.")
            exit(1)
        }

        let service = RcloneService(executableURL: URL(fileURLWithPath: executablePath))

        do {
            let version = try await service.version()
            print("Версия: \(version)")
            check(version.lowercased().contains("rclone v"), "получение версии rclone")

            let remotes = try await service.listRemotes()
            print("Yandex remotes: \(remotes.map(\.rcloneName))")
            check(!remotes.isEmpty, "получение подключений типа yandex")

            guard let remote = remotes.first else {
                exit(failures == 0 ? 1 : 0)
            }

            try await service.checkConnection(remote: remote)
            check(true, "проверка подключения \(remote.rcloneName)")

            let rootItems = try await service.listDirectory(remote: remote, path: "")
            print("Корень \(remote.rcloneName): \(rootItems.count) элементов")
            for item in rootItems.prefix(10) {
                print("  \(item.isDir ? "[папка]" : "[файл] ") \(item.name)  \(item.size) байт")
            }
            check(true, "чтение корневой папки через lsjson")

            if let firstDirectory = rootItems.first(where: \.isDir) {
                let nestedItems = try await service.listDirectory(
                    remote: remote,
                    path: firstDirectory.path
                )
                print("Вложенная папка «\(firstDirectory.name)»: \(nestedItems.count) элементов")
                for item in nestedItems.prefix(10) {
                    print("  \(item.isDir ? "[папка]" : "[файл] ") \(item.name)  \(item.size) байт")
                }
                check(true, "переход во вложенную папку")

                let joined = RcloneService.rclonePath(
                    remoteName: remote.name,
                    path: "/\(firstDirectory.path)/"
                )
                check(!joined.contains("//") && !joined.hasSuffix("/"), "нормализация пути без shell-конкатенации")
            }

            let missingPath = "__yandex_downloader_missing_\(UUID().uuidString)"
            do {
                _ = try await service.listDirectory(remote: remote, path: missingPath)
                check(false, "обработка ошибки для несуществующей папки")
            } catch {
                print("Ожидаемая ошибка: \(error.localizedDescription)")
                check(true, "обработка ошибки для несуществующей папки")
            }
        } catch {
            print("FAIL: сервисный слой: \(error.localizedDescription)")
            failures += 1
        }

        let start = Date()
        do {
            let result = try await ProcessRunner.shared.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 1
            )
            let elapsed = Date().timeIntervalSince(start)
            print(String(format: "Тайм-аут: timedOut=%@, прошло %.2f с", "\(result.timedOut)", elapsed))
            check(result.timedOut && elapsed < 4, "тайм-аут процесса")
        } catch {
            print("FAIL: тайм-аут: \(error.localizedDescription)")
            failures += 1
        }

        print(failures == 0 ? "ИТОГ: все проверки пройдены" : "ИТОГ: ошибок — \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
