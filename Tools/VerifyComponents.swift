import Foundation

/// Автономная проверка DependencyManager, каталога компонентов и
/// Mach-O-инспектора без запуска GUI.
///
/// Компилируется вместе с:
///   Services/DependencyCatalog.swift, Services/DependencyManager.swift,
///   Services/MachOArchitecture.swift, Services/ProcessRunner.swift,
///   Services/Platform/ProcessRunning.swift, Services/Platform/DependencyLocating.swift
@main
struct VerifyComponents {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // --- 1. Каталог -------------------------------------------------------

        print("— Каталог встроенных компонентов")
        check(DependencyCatalog.rclone.pinnedVersion == "1.76.0", "rclone: зафиксирована версия 1.76.0")
        check(DependencyCatalog.aria2.pinnedVersion == "1.37.0", "aria2: зафиксирована версия 1.37.0")
        check(DependencyCatalog.rclone.bundledSHA256.count == 64, "rclone: SHA-256 присутствует")
        check(DependencyCatalog.aria2.bundledSHA256.count == 64, "aria2: SHA-256 присутствует")
        check(DependencyCatalog.rclone.bundledRelativePath == "Contents/Helpers/rclone", "rclone: путь Contents/Helpers/rclone")
        check(DependencyCatalog.aria2.bundledRelativePath == "Contents/Helpers/aria2c", "aria2: путь Contents/Helpers/aria2c")
        check(
            DependencyCatalog.rclone.userPathDefaultsKey == "rcloneCustomPath"
                && DependencyCatalog.aria2.userPathDefaultsKey == "aria2CustomPath",
            "UserDefaults-ключи пользовательских путей сохранены для совместимости"
        )

        // --- 2. Поставка Vendor ----------------------------------------------

        print("— Поставка Vendor/: наличие и хеши")
        let vendorRclone = URL(fileURLWithPath: "Vendor/Binaries/rclone")
        let vendorAria2 = URL(fileURLWithPath: "Vendor/Binaries/aria2c")
        check(FileManager.default.isExecutableFile(atPath: vendorRclone.path), "Vendor/Binaries/rclone существует и исполняется")
        check(FileManager.default.isExecutableFile(atPath: vendorAria2.path), "Vendor/Binaries/aria2c существует и исполняется")

        let vendorRcloneHash = await DependencyManager.sha256Hex(ofFileAt: vendorRclone)
        let vendorAria2Hash = await DependencyManager.sha256Hex(ofFileAt: vendorAria2)
        check(vendorRcloneHash == DependencyCatalog.rclone.bundledSHA256, "фактический SHA-256 rclone совпадает с каталогом")
        check(vendorAria2Hash == DependencyCatalog.aria2.bundledSHA256, "фактический SHA-256 aria2c совпадает с каталогом")

        // --- 3. Mach-O инспектор ---------------------------------------------

        print("— MachOArchitecture")
        let rcloneArches = MachOArchitecture.architectures(ofFileAt: vendorRclone)
        let aria2Arches = MachOArchitecture.architectures(ofFileAt: vendorAria2)
        print("  rclone: \(rcloneArches), aria2c: \(aria2Arches), host: \(MachOArchitecture.hostArchitecture)")
        check(rcloneArches == ["arm64"], "rclone распознан как arm64 Mach-O без внешних утилит")
        check(aria2Arches == ["arm64"], "aria2c распознан как arm64 Mach-O без внешних утилит")
        check(MachOArchitecture.isCompatible(withHost: rcloneArches), "архитектура rclone совместима с текущим Mac")
        check(MachOArchitecture.isCompatible(withHost: ["x86_64"]) || MachOArchitecture.hostArchitecture != "arm64", "x86_64 допускается только через Rosetta на Apple Silicon")
        let notMachO = MachOArchitecture.architectures(of: Data("не mach-o файл".utf8))
        check(notMachO.isEmpty, "не-Mach-O файл распознан как пустой список архитектур (не запускается)")

        let parsedVersion = DependencyManager.firstSemanticVersion(in: "rclone v1.76.0")
        check(parsedVersion == "1.76.0", "извлечение семантической версии из строки rclone")
        check(DependencyManager.firstSemanticVersion(in: "aria2 version 1.37.0") == "1.37.0", "извлечение семантической версии из строки aria2")
        check(
            DependencyManager.compareVersions("1.35.0", "1.37.0") == .orderedAscending
                && DependencyManager.compareVersions("1.76.0", "1.76.0") == .orderedSame
                && DependencyManager.compareVersions("2.0", "1.37.0") == .orderedDescending,
            "сравнение версий (ascending/same/descending)"
        )

        // --- 4. Фикстуры -------------------------------------------------------

        let fm = FileManager.default
        let fixtureRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dd-verify-components-\(UUID().uuidString)", isDirectory: true)
        let goodBundle = fixtureRoot.appendingPathComponent("Good.app", isDirectory: true)
        let helpers = goodBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let frameworks = goodBundle.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        try? fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        try? fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        try? fm.copyItem(at: vendorRclone, to: helpers.appendingPathComponent("rclone"))
        try? fm.copyItem(at: vendorAria2, to: helpers.appendingPathComponent("aria2c"))
        for dylib in ["libssl.4.dylib", "libcrypto.4.dylib", "libssh2.1.dylib", "libcares.2.dylib", "libsqlite3.dylib", "libintl.8.dylib"] {
            try? fm.copyItem(
                at: URL(fileURLWithPath: "Vendor/Binaries/dylibs/\(dylib)"),
                to: frameworks.appendingPathComponent(dylib)
            )
        }

        // Бандл с испорченным встроенным rclone (реальный Mach-O, другой хеш).
        let tamperedBundle = fixtureRoot.appendingPathComponent("Tampered.app", isDirectory: true)
        let tamperedHelpers = tamperedBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try? fm.createDirectory(at: tamperedHelpers, withIntermediateDirectories: true)
        try? fm.copyItem(at: vendorAria2, to: tamperedHelpers.appendingPathComponent("rclone"))

        // Пользовательская копия вне бандла.
        let userDirectory = fixtureRoot.appendingPathComponent("user", isDirectory: true)
        try? fm.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        let userRclone = userDirectory.appendingPathComponent("rclone-tool")
        try? fm.copyItem(at: vendorRclone, to: userRclone)

        // Пустышка: исполняемый файл, не являющийся Mach-O => не запускаем.
        let fakeBinary = userDirectory.appendingPathComponent("rclone")
        try? Data("#!/bin/sh\necho hi\n".utf8).write(to: fakeBinary)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)

        func makeDefaults() -> UserDefaults {
            UserDefaults(suiteName: "verify-components-\(UUID().uuidString)")!
        }

        struct EmptySystemLocator: DependencyLocating {
            func systemCandidatePaths(executableName: String) -> [String] { [] }
        }
        let noSystem = EmptySystemLocator()

        // --- 5. Валидация встроенных компонентов ------------------------------

        print("— DependencyManager: корректный встроенный компонент")
        let goodManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { goodBundle },
            defaults: makeDefaults()
        )
        let rcloneStatus = await goodManager.validate(.rclone)
        print("  \(rcloneStatus)")
        check(rcloneStatus.isAvailable, "rclone из Good.app доступен")
        check(rcloneStatus.source == .bundled, "источник rclone — встроенный")
        check(rcloneStatus.version == "1.76.0", "версия встроенного rclone определена автоматически")
        check(rcloneStatus.state == .ready, "статус встроенного rclone — Готов")
        check(rcloneStatus.integrityVerified, "целостность встроенного rclone подтверждена SHA-256")
        check(goodManager.resolvedURL(for: .rclone)?.path.hasSuffix("Contents/Helpers/rclone") == true, "resolvedURL указывает на встроенный helper")

        let aria2Status = await goodManager.validate(.aria2)
        print("  \(aria2Status)")
        check(aria2Status.isAvailable && aria2Status.source == .bundled, "aria2 из Good.app: встроенный и доступный")
        check(aria2Status.version == "1.37.0", "версия встроенного aria2 — 1.37.0")
        check(
            goodManager.syncCandidateURL(for: .rclone) == goodManager.resolvedURL(for: .rclone),
            "syncCandidateURL возвращает валидированный URL без повторных тяжёлых проверок"
        )

        // --- 6. Испорченный встроенный бинарник -------------------------------

        print("— Испорченный встроенный rclone (SHA-256 не совпал)")
        let tamperedManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { tamperedBundle },
            defaults: makeDefaults()
        )
        let tamperedStatus = await tamperedManager.validate(.rclone)
        print("  \(tamperedStatus)")
        check(!tamperedStatus.isAvailable, "изменённый встроенный rclone не используется")
        check(tamperedStatus.source == nil, "подмена встроенного rclone не считается компонентом")
        check(
            (tamperedStatus.message ?? "").lowercased().contains("integrity"),
            "сообщение пользователю объясняет отказ от изменённого встроенного файла"
        )
        check(
            tamperedManager.syncCandidateURL(for: .rclone) == nil,
            "движки не получают URL для испорченного встроенного компонента"
        )

        // --- 7. Пользовательский источник -------------------------------------

        print("— Пользовательский путь и сброс")
        let userDefaults = makeDefaults()
        let userManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { goodBundle },
            defaults: userDefaults
        )
        // Валидный бандл + пользовательский путь: приоритет у пользователя.
        userManager.setUserPath(userRclone, for: .rclone)
        let userStatus = await userManager.validate(.rclone)
        print("  \(userStatus)")
        check(userStatus.source == .user, "при пользовательском пути источник — пользовательский")
        if case .warning(let message) = userStatus.state {
            check(message.lowercased().contains("external"), "пользовательский компонент помечен предупреждением о доверии")
        } else {
            check(false, "пользовательский компонент помечен предупреждением о доверии")
        }
        userManager.setUserPath(nil, for: .rclone)
        let reverted = await userManager.validate(.rclone)
        check(reverted.source == .bundled && reverted.isAvailable, "после сброса снова работает встроенный компонент")

        // --- 8. Не-Mach-O файл не запускается ---------------------------------

        print("— Файл-пустышка не признаётся компонентом")
        userDefaults.set(fakeBinary.path, forKey: DependencyCatalog.rclone.userPathDefaultsKey)
        let tamperedBundleWithoutHashManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { fixtureRoot.appendingPathComponent("Missing.app", isDirectory: true) },
            defaults: userDefaults
        )
        let fakeStatus = await tamperedBundleWithoutHashManager.validate(.rclone)
        print("  \(fakeStatus)")
        check(!fakeStatus.isAvailable, "произвольный скрипт с именем rclone не используется")

        // --- 9. Регистрация будущих компонентов -------------------------------

        print("— Регистрация нового компонента без изменения менеджера")
        let futureDefaults = makeDefaults()
        let futureManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { goodBundle },
            defaults: futureDefaults
        )
        let ytDlp = DependencyDescriptor(
            id: .ytDlp,
            displayName: "yt-dlp (будущее)",
            executableName: "yt-dlp",
            pinnedVersion: "",
            bundledSHA256: "",
            bundledRelativePath: "Contents/Helpers/yt-dlp",
            versionArguments: ["--version"],
            versionOutputNeedle: "yt-dlp",
            purposeDescription: "Загрузка видео (не устанавливается на этом этапе).",
            userPathDefaultsKey: "ytDlpCustomPath"
        )
        futureManager.register(ytDlp)
        check(futureManager.componentIDs().contains(.ytDlp), "новый компонент появился в списке без изменения кода менеджера")
        let futureStatus = await futureManager.validate(.ytDlp)
        print("  \(futureStatus)")
        check(!futureStatus.isAvailable, "незарегистрированная поставка не создаёт фиктивный рабочий компонент")

        // --- 10. Системный источник — только последний приоритет --------------

        print("— Приоритет источников")
        check(
            MacOSDependencyLocator().systemCandidatePaths(executableName: "rclone") == ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"],
            "macOS-локатор знает исторические системные пути rclone"
        )
        check(
            MacOSDependencyLocator().systemCandidatePaths(executableName: "aria2c") == ["/opt/homebrew/bin/aria2c", "/usr/local/bin/aria2c", "/opt/local/bin/aria2c", "/usr/bin/aria2c"],
            "macOS-локатор знает исторические системные пути aria2c"
        )
        check(
            MacOSDependencyLocator().systemCandidatePaths(executableName: "yt-dlp").isEmpty,
            "для незнакомых компонентов системные пути не выдумываются"
        )

        // --- Итог ------------------------------------------------------------

        try? fm.removeItem(at: fixtureRoot)

        // --- 11. Реальный собранный бандл (dist/DownDone.app), если есть ------

        let distApp = URL(fileURLWithPath: "dist/DownDone.app")
        if fm.fileExists(atPath: distApp.appendingPathComponent("Contents/Helpers/rclone").path) {
            print("— Реальный dist/DownDone.app (переносимый бандл)")
            let distDefaults = makeDefaults()
            let distManager = DependencyManager(
                locator: noSystem,
                bundleURLProvider: { distApp },
                defaults: distDefaults
            )
            distDefaults.removeObject(forKey: DependencyCatalog.rclone.userPathDefaultsKey)
            distDefaults.removeObject(forKey: DependencyCatalog.aria2.userPathDefaultsKey)
            let distRclone = await distManager.validate(.rclone)
            let distAria2 = await distManager.validate(.aria2)
            print("  rclone: \(distRclone.source.map { $0.rawValue } ?? "nil") \(distRclone.version ?? "-")")
            print("  aria2:  \(distAria2.source.map { $0.rawValue } ?? "nil") \(distAria2.version ?? "-")")
            check(distRclone.isAvailable && distRclone.source == .bundled && distRclone.version == "1.76.0",
                  "встроенный rclone из dist-бандла валиден откуда угодно")
            check(distAria2.isAvailable && distAria2.source == .bundled && distAria2.version == "1.37.0",
                  "встроенный aria2 из dist-бандла валиден откуда угодно")
            check(distRclone.state == .ready && distAria2.state == .ready, "оба компонента dist-бандла: Готов")
        } else {
            print("— dist/DownDone.app не найден: проверка переноса пропущена (соберите через scripts/build-dist.sh)")
        }

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}
