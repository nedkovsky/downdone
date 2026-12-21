import CryptoKit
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

        // --- 10a. Область действия OPENSSL_MODULES для aria2 -----------------

        print("— Aria2RuntimeEnvironment: только для встроенного aria2c")
        let osslModulesDir = frameworks.appendingPathComponent("ossl-modules", isDirectory: true)
        try? fm.createDirectory(at: osslModulesDir, withIntermediateDirectories: true)
        try? fm.copyItem(
            at: URL(fileURLWithPath: "Vendor/Modules/legacy.dylib"),
            to: osslModulesDir.appendingPathComponent("legacy.dylib")
        )
        let bundledAria2URL = helpers.appendingPathComponent("aria2c")
        let bundledEnv = Aria2RuntimeEnvironment.values(for: bundledAria2URL)
        check(
            bundledEnv["OPENSSL_MODULES"] == osslModulesDir.standardizedFileURL.path,
            "для встроенного aria2c задаётся OPENSSL_MODULES на Frameworks/ossl-modules"
        )
        let brewAria2URL = URL(fileURLWithPath: "/opt/homebrew/bin/aria2c")
        check(
            Aria2RuntimeEnvironment.values(for: brewAria2URL).isEmpty,
            "для системного Homebrew aria2c OPENSSL_MODULES не передаётся"
        )
        check(
            Aria2RuntimeEnvironment.merging(["NO_PROXY": ""], for: brewAria2URL) == ["NO_PROXY": ""],
            "merging сохраняет пользовательские переменные для внешнего aria2c"
        )

        // --- 10b. Отменённая валидация не отравляет DependencyManager --------

        print("— Отмена валидации не записывает Not found")
        let cancelledManager = DependencyManager(
            locator: noSystem,
            bundleURLProvider: { goodBundle },
            defaults: makeDefaults()
        )
        let cancelledTask = Task {
            await cancelledManager.validateAll()
        }
        cancelledTask.cancel()
        await cancelledTask.value
        check(
            cancelledManager.syncCandidateURL(for: .aria2)?.standardizedFileURL == bundledAria2URL.standardizedFileURL,
            "отменённый validateAll не сбрасывает syncCandidateURL(for: .aria2) в nil"
        )
        let recoveredAria2 = await cancelledManager.validate(.aria2)
        check(
            recoveredAria2.isAvailable && recoveredAria2.source == .bundled && recoveredAria2.state == .ready,
            "повторная валидация aria2 после отмены возвращает bundled/ready"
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

        // 12. Подписанный манифест компонентов: Ed25519, защита от подмены и отката, выбор обновлений.
        print("— Подписанный манифест компонентов (ComponentsManifestUpdater)")
        let signingKey = Curve25519.Signing.PrivateKey()
        let pubB64 = signingKey.publicKey.rawRepresentation.base64EncodedString()
        let manifestJSON = Data("""
        {
          "schemaVersion": 1,
          "revision": 4,
          "publishedAt": "2026-12-07T00:00:00Z",
          "platforms": {
            "macos-arm64": {
              "rclone": {
                "version": "1.77.0",
                "url": "https://downloads.rclone.org/v1.77.0/rclone-v1.77.0-osx-arm64.zip",
                "archiveSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "binarySha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                "archiveMember": "rclone-v1.77.0-osx-arm64/rclone",
                "sizeLimit": 100663296
              },
              "yt-dlp": {
                "version": "2026.12.01",
                "url": "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.01/yt-dlp_macos",
                "archiveSha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                "binarySha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                "archiveMember": null,
                "sizeLimit": 100663296
              }
            }
          }
        }
        """.utf8)
        var signedPayload = ComponentsManifestUpdater.domainPrefix
        signedPayload.append(manifestJSON)
        let signature = try! signingKey.signature(for: signedPayload)
        let sigB64 = signature.base64EncodedString()

        let verified = try? ComponentsManifestUpdater.verifyAndDecode(
            manifestData: manifestJSON,
            signatureBase64: sigB64,
            publicKeyBase64: pubB64,
            minimumRevision: 1
        )
        check(verified?.revision == 4, "подписанный манифест прошёл проверку Ed25519")

        var tampered = manifestJSON
        tampered[10] ^= 0x01
        let tamperedRes = try? ComponentsManifestUpdater.verifyAndDecode(
            manifestData: tampered,
            signatureBase64: sigB64,
            publicKeyBase64: pubB64,
            minimumRevision: 1
        )
        check(tamperedRes == nil, "изменённый манифест отклонён по Ed25519")

        let rollbackRes = try? ComponentsManifestUpdater.verifyAndDecode(
            manifestData: manifestJSON,
            signatureBase64: sigB64,
            publicKeyBase64: pubB64,
            minimumRevision: 5
        )
        check(rollbackRes == nil, "откат на более старую ревизию манифеста отклонён")

        let descriptors = Dictionary(uniqueKeysWithValues: DependencyCatalog.bundled.map { ($0.id, $0) })
        let mockStatuses = DependencyCatalog.bundled.map { desc in
            ComponentStatus(
                id: desc.id,
                displayName: desc.displayName,
                version: desc.pinnedVersion,
                path: "/tmp/\(desc.executableName)",
                architecture: "arm64",
                source: .bundled,
                isAvailable: true,
                state: .ready,
                integrityVerified: true,
                message: nil
            )
        }
        let offers = ComponentsManifestUpdater.availableUpdates(
            manifest: verified,
            officialYTDLPVersion: "2026.12.05",
            statuses: mockStatuses,
            descriptors: descriptors,
            userOverriddenIDs: []
        )
        check(offers[.rclone]?.availableVersion == "1.77.0", "для rclone найдено обновление из подписанного манифеста")
        check(offers[.ytDlp]?.availableVersion == "2026.12.05" && offers[.ytDlp]?.source == .ytdlpOfficial,
              "для yt-dlp выбран более свежий официальный релиз поверх манифеста")
        let skippedOffers = ComponentsManifestUpdater.availableUpdates(
            manifest: verified,
            officialYTDLPVersion: "2026.12.05",
            statuses: mockStatuses,
            descriptors: descriptors,
            userOverriddenIDs: [.rclone, .ytDlp]
        )
        check(skippedOffers.isEmpty, "пользовательские пути не перезаписываются автообновлениями")

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}
