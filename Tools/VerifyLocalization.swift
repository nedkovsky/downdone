import Foundation

@main
struct VerifyLocalization {
    static func main() {
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            if condition {
                print("  OK: \(label)")
            } else {
                print("  FAIL: \(label)")
                failures += 1
            }
        }

        let allLanguages = AppLanguage.bundledLanguageCodes
        check(allLanguages.count == 17, "AppLanguage bundles all 17 Tier 1 + Tier 2 languages")

        // Compile Localizable.xcstrings for all 17 languages into a temporary .app bundle
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-verify-l10n-\(UUID().uuidString)")
        let resourcesDir = tempRoot
            .appendingPathComponent("Test.app")
            .appendingPathComponent("Contents")
            .appendingPathComponent("Resources")

        defer { try? FileManager.default.removeItem(at: tempRoot) }

        do {
            try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            var args = [
                "xcstringstool", "compile",
                "DownDone/Resources/Localizable.xcstrings",
                "--output-directory", resourcesDir.path
            ]
            for lang in allLanguages {
                args.append(contentsOf: ["--language", lang])
            }
            proc.arguments = args
            try proc.run()
            proc.waitUntilExit()
            check(proc.terminationStatus == 0, "xcstringstool compiles Localizable.xcstrings for all 17 languages")
        } catch {
            check(false, "xcstringstool launch failed: \(error)")
            exit(1)
        }

        guard let testBundle = Bundle(url: tempRoot.appendingPathComponent("Test.app")) else {
            check(false, "Test.app bundle created")
            exit(1)
        }

        // 1. English mode
        L10n.setRootBundle(testBundle, languageCode: "en")
        check(L10n.t("Settings") == "Settings", "en: static string Settings")
        check(L10n.t("Language") == "Language", "en: static string Language")
        check(L10n.t("theme.system", default: "System") == "System", "en: theme.system")
        check(L10n.t("dependency.source.system", default: "System") == "System", "en: dependency.source.system")
        check(L10n.t("filter.failed", default: "Failed") == "Failed", "en: filter.failed")
        check(L10n.t("Failed") == "Failed", "en: status Failed")
        check(ItemCountFormatter.string(1) == "1 item", "en: plural 1 item")
        check(ItemCountFormatter.string(5) == "5 items", "en: plural 5 items")
        check(L10n.plural("%lld files", count: 1) == "1 file", "en: plural 1 file")
        check(L10n.plural("%lld files", count: 3) == "3 files", "en: plural 3 files")
        check(L10n.plural("%lld downloads", count: 1) == "1 download", "en: plural 1 download")
        check(L10n.plural("%lld downloads", count: 4) == "4 downloads", "en: plural 4 downloads")
        check(SidebarLayout.insertTitle == "Paste", "en: dynamic SidebarLayout.insertTitle")
        check(ProviderRegistry.yandexDiskProvider.displayName == "Yandex Disk", "en: dynamic StorageProvider.displayName")
        check(AppThemePreference.system.title == "System", "en: AppThemePreference.system")
        check(DependencyComponentSource.system.title == "System", "en: DependencyComponentSource.system")
        check(FileSizeFormatter.string(for: 0) == "0 bytes", "en: FileSizeFormatter zero")
        check(DownloadFormatter.eta(30) == "30 s", "en: DownloadFormatter.eta")

        // 2. Instant switch to Russian (no restart)
        L10n.update(languageCode: "ru")
        check(L10n.t("Settings") == "Настройки", "ru: static string Settings -> Настройки")
        check(L10n.t("Language") == "Язык", "ru: static string Language -> Язык")
        check(L10n.t("theme.system", default: "System") == "Системная", "ru: theme.system -> Системная")
        check(L10n.t("dependency.source.system", default: "System") == "Системный", "ru: dependency.source.system -> Системный")
        check(L10n.t("filter.failed", default: "Failed") == "Ошибки", "ru: filter.failed -> Ошибки")
        check(L10n.t("Failed") == "Ошибка", "ru: status Failed -> Ошибка")
        check(ItemCountFormatter.string(1) == "1 объект", "ru: plural 1 объект")
        check(ItemCountFormatter.string(2) == "2 объекта", "ru: plural 2 объекта")
        check(ItemCountFormatter.string(5) == "5 объектов", "ru: plural 5 объектов")
        check(ItemCountFormatter.string(21) == "21 объект", "ru: plural 21 объект")
        check(L10n.plural("%lld files", count: 1) == "1 файл", "ru: plural 1 файл")
        check(L10n.plural("%lld files", count: 2) == "2 файла", "ru: plural 2 файла")
        check(L10n.plural("%lld files", count: 5) == "5 файлов", "ru: plural 5 файлов")
        check(L10n.plural("%lld downloads", count: 1) == "1 загрузка", "ru: plural 1 загрузка")
        check(L10n.plural("%lld downloads", count: 3) == "3 загрузки", "ru: plural 3 загрузки")
        check(L10n.plural("%lld downloads", count: 7) == "7 загрузок", "ru: plural 7 загрузок")
        check(SidebarLayout.insertTitle == "Вставить", "ru: dynamic SidebarLayout.insertTitle -> Вставить")
        check(ProviderRegistry.yandexDiskProvider.displayName == "Яндекс Диск", "ru: dynamic StorageProvider.displayName -> Яндекс Диск")
        check(FileSizeFormatter.string(for: 0) == "0 байт", "ru: FileSizeFormatter zero -> 0 байт")
        check(DownloadFormatter.eta(30) == "30 с", "ru: DownloadFormatter.eta -> 30 с")

        // 3. Smoke-check all 17 languages dynamically at runtime
        for code in allLanguages {
            L10n.update(languageCode: code)
            let settings = L10n.t("Settings")
            let paste = SidebarLayout.insertTitle
            let p1 = ItemCountFormatter.string(1)
            let p5 = ItemCountFormatter.string(5)
            check(!settings.isEmpty && (code == "en" || settings != "Settings"), "\(code): Settings localized (\(settings))")
            check(!paste.isEmpty, "\(code): Paste localized (\(paste))")
            check(p1.contains("1") && p5.contains("5"), "\(code): plurals formatted (\(p1) / \(p5))")
        }

        // 4. Switch back to English instantaneously
        L10n.update(languageCode: "en")
        check(SidebarLayout.insertTitle == "Paste", "en again: SidebarLayout.insertTitle -> Paste")
        check(ProviderRegistry.yandexDiskProvider.displayName == "Yandex Disk", "en again: StorageProvider.displayName -> Yandex Disk")

        print(failures == 0 ? "RESULT: all 17-language localization checks passed" : "RESULT: \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
