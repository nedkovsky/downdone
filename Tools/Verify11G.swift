import CryptoKit
import Darwin
import Foundation

// Автономная проверка этапа 11G:
// - Bencode-кодировщик (round-trip, строгая сортировка ключей по сырым UTF-8 байтам);
// - TorrentCreator (один файл, вложенная папка, кириллица, несколько файлов, проверка SHA-1 кусков,
//   round-trip с TorrentMetadataParser и TorrentMagnet, оптимальный размер куска);
// - Отклонение пустого выбора, 0-байтных файлов и побега симлинков за пределы корня;
// - Реальный локальный запуск раздачи через aria2c: RPC, isSeeder == true, права 0600/0700,
//   SleepPreventer, чистое завершение без оставшихся процессов и временного конфига.

@MainActor
@main
struct Verify11G {
    static var failures = 0

    static func check(_ condition: Bool, _ label: String) {
        if condition {
            print("  PASS: \(label)")
        } else {
            print("  FAIL: \(label)")
            failures += 1
        }
    }

    static func main() async {
        print("== Проверка этапа 11G: Torrent-файл (без сайта) ==")

        await testBencodeEncoder()
        await testSingleFileTorrent()
        await testNestedCyrillicFolderTorrent()
        await testMultiSelectionCommonAncestor()
        await testOptimalPieceLengths()
        await testValidationAndSymlinkRejection()
        await testPeerParsingActivityPhaseAndConfig()
        await testLiveLocalSeeding()

        print("")
        if failures == 0 {
            print("ИТОГ: ВСЕ ПРОВЕРКИ ЭТАПА 11G ПРОЙДЕНЫ")
            exit(0)
        } else {
            print("ИТОГ: ПРОВАЛЕНО ПРОВЕРОК: \(failures)")
            exit(1)
        }
    }

    // MARK: - 1. Bencode round-trip & key order

    static func testBencodeEncoder() async {
        print("\n[1] TorrentBencode.encode round-trip и порядок ключей")

        let dict: BencodeValue = .dictionary([
            "zebra": .integer(42),
            "alpha": .bytes(Data("Привет, мир!".utf8)),
            "zero": .integer(0),
            "neg": .integer(-12345),
            "list": .list([
                .integer(1),
                .bytes(Data([0x00, 0xFF, 0x10])),
                .dictionary(["b": .integer(2), "a": .integer(1)])
            ]),
            "info": .dictionary([
                "piece length": .integer(262144),
                "name": .bytes(Data("sample.bin".utf8))
            ])
        ])

        let encoded = TorrentBencode.encode(dict)
        let encodedText = String(decoding: encoded, as: UTF8.self)

        // Ключи словаря должны идти строго в порядке сырых байтов UTF-8:
        // alpha < info < list < neg < zebra < zero
        let idxAlpha = encodedText.range(of: "5:alpha")?.lowerBound
        let idxInfo = encodedText.range(of: "4:info")?.lowerBound
        let idxList = encodedText.range(of: "4:list")?.lowerBound
        let idxNeg = encodedText.range(of: "3:neg")?.lowerBound
        let idxZebra = encodedText.range(of: "5:zebra")?.lowerBound
        let idxZero = encodedText.range(of: "4:zero")?.lowerBound

        check(
            idxAlpha != nil && idxInfo != nil && idxList != nil &&
            idxNeg != nil && idxZebra != nil && idxZero != nil &&
            idxAlpha! < idxInfo! && idxInfo! < idxList! &&
            idxList! < idxNeg! && idxNeg! < idxZebra! && idxZebra! < idxZero!,
            "ключи корневого словаря отсортированы строго по сырым UTF-8 байтам"
        )

        do {
            let parsed = try BencodeParser.parse(encoded)
            check(parsed.value == dict, "round-trip BencodeParser.parse(TorrentBencode.encode(dict)) == dict")
            check(parsed.infoBytes != nil, "парсер извлекает диапазон байтов info")
        } catch {
            check(false, "round-trip bencode не удался: \(error)")
        }
    }

    // MARK: - 2. Single file torrent

    static func testSingleFileTorrent() async {
        print("\n[2] TorrentCreator: одиночный файл + проверка SHA-1 кусков + round-trip")

        let tempDir = makeTempDir("single")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("sample-video.bin")
        let size = 600 * 1024 // 600 KiB -> 3 куска по 256 KiB (256 + 256 + 88)
        let payload = deterministicBytes(count: size, seed: 0x11)
        do {
            try payload.write(to: fileURL)
        } catch {
            check(false, "не удалось записать тестовый файл: \(error)")
            return
        }

        do {
            let created = try await TorrentCreator.create(from: [fileURL])
            check(created.displayName == "sample-video.bin", "displayName совпадает с именем файла")
            check(created.totalSize == Int64(size), "totalSize == 600 KiB")
            check(created.fileCount == 1, "fileCount == 1")
            check(created.infoHash.count == 40, "infoHash — 40 hex-символов")
            check(created.indexOutMap == [1: "sample-video.bin"], "indexOutMap указывает на исходный файл")

            let parsed = try TorrentMetadataParser.parse(
                data: created.torrentData,
                sourceKind: .torrentFile,
                policy: .production
            )
            check(parsed.infoHash == created.infoHash, "TorrentMetadataParser.parse: infoHash совпадает")
            check(parsed.totalSize == created.totalSize, "TorrentMetadataParser.parse: totalSize совпадает")
            check(parsed.files.count == 1, "TorrentMetadataParser.parse: 1 файл")
            check(!parsed.isMultiFile, "TorrentMetadataParser.parse: single-file режим")
            check(!parsed.isPrivate, "флаг private отсутствует (DHT/PEX разрешены)")
            check(parsed.pieceLength == 256 * 1024, "pieceLength == 256 KiB")

            // Сверяем SHA-1 каждого куска напрямую
            let bencode = try BencodeParser.parse(created.torrentData)
            if case .bytes(let piecesData)? = bencode.infoDictionary?["pieces"] {
                check(piecesData.count == 3 * 20, "ровно 3 куска по 20 байт")
                let piece0 = Data(Insecure.SHA1.hash(data: payload[0..<(256 * 1024)]))
                let piece1 = Data(Insecure.SHA1.hash(data: payload[(256 * 1024)..<(512 * 1024)]))
                let piece2 = Data(Insecure.SHA1.hash(data: payload[(512 * 1024)..<size]))
                check(piecesData == piece0 + piece1 + piece2, "SHA-1 всех 3 кусков точно совпадают с данными")
            } else {
                check(false, "поле info.pieces не найдено")
            }

            // Проверяем magnet-ссылку
            let magnet = try TorrentMagnet.parse(created.magnetURI, policy: .production)
            check(magnet.infoHash == created.infoHash, "magnetURI содержит тот же infoHash")
            check(magnet.displayName == "sample-video.bin", "magnetURI содержит displayName")
            check(magnet.trackers.count == TorrentCreator.defaultTrackers.count, "magnetURI содержит все публичные трекеры")
        } catch {
            check(false, "TorrentCreator.create(single) упал: \(error)")
        }
    }

    // MARK: - 3. Nested folder with Cyrillic filenames

    static func testNestedCyrillicFolderTorrent() async {
        print("\n[3] TorrentCreator: вложенная папка с кириллицей")

        let tempDir = makeTempDir("cyrillic")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let folderURL = tempDir.appendingPathComponent("Документы 2026", isDirectory: true)
        let subDirURL = folderURL.appendingPathComponent("Фото и видео", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: subDirURL, withIntermediateDirectories: true)
            let data1 = deterministicBytes(count: 180 * 1024, seed: 0x22)
            let data2 = deterministicBytes(count: 200 * 1024, seed: 0x33)
            try data1.write(to: folderURL.appendingPathComponent("Отчёт.txt"))
            try data2.write(to: subDirURL.appendingPathComponent("Снимок экрана.bin"))
        } catch {
            check(false, "не удалось подготовить кириллическую папку: \(error)")
            return
        }

        do {
            let created = try await TorrentCreator.create(from: [folderURL])
            check(created.fileCount == 2, "2 файла в многофайловом торренте")
            check(created.totalSize == Int64(380 * 1024), "totalSize == 380 KiB")
            check(created.displayName == "Документы 2026", "кириллическое имя папки сохранено")

            let parsed = try TorrentMetadataParser.parse(
                data: created.torrentData,
                sourceKind: .torrentFile,
                policy: .production
            )
            check(parsed.infoHash == created.infoHash, "infoHash совпадает после парсинга")
            check(parsed.isMultiFile, "многофайловый торрент распознан")
            check(parsed.files.count == 2, "оба файла присутствуют в метаданных")
            check(parsed.totalSize == created.totalSize, "суммарный размер совпадает")

            // Проверяем, что все пути из indexOutMap реально существуют на диске под rootDirectory
            var allExist = true
            for (_, relPath) in created.indexOutMap {
                let full = created.rootDirectory.appendingPathComponent(relPath)
                if !FileManager.default.fileExists(atPath: full.path) {
                    allExist = false
                }
            }
            check(allExist && created.indexOutMap.count == 2, "indexOutMap точно указывает на исходные файлы на диске")
        } catch {
            check(false, "TorrentCreator.create(cyrillic folder) упал: \(error)")
        }
    }

    // MARK: - 4. Multiple items from different subdirectories

    static func testMultiSelectionCommonAncestor() async {
        print("\n[4] TorrentCreator: выбор нескольких файлов из разных подпапок")

        let tempDir = makeTempDir("multi")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dirA = tempDir.appendingPathComponent("DirA", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("DirB", isDirectory: true)
        let fileA = dirA.appendingPathComponent("readme.txt")
        let fileB = dirB.appendingPathComponent("readme.txt") // намеренно совпадающее имя

        do {
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try Data("Alpha content".utf8).write(to: fileA)
            try Data("Beta content!".utf8).write(to: fileB)
        } catch {
            check(false, "не удалось создать файлы для multi-selection: \(error)")
            return
        }

        do {
            let created = try await TorrentCreator.create(from: [fileA, fileB], name: "Сборка")
            check(created.fileCount == 2, "2 файла в сборке")
            check(created.displayName == "Сборка", "пользовательское имя применено")

            let parsed = try TorrentMetadataParser.parse(
                data: created.torrentData,
                sourceKind: .torrentFile,
                policy: .production
            )
            check(parsed.infoHash == created.infoHash, "infoHash совпадает для multi-selection")
            check(parsed.files.count == 2, "коллизия имён readme.txt разрешена без ошибок")

            let resolvedA = created.rootDirectory.appendingPathComponent(created.indexOutMap[1] ?? "")
            let resolvedB = created.rootDirectory.appendingPathComponent(created.indexOutMap[2] ?? "")
            check(
                FileManager.default.fileExists(atPath: resolvedA.path) &&
                FileManager.default.fileExists(atPath: resolvedB.path),
                "общий предок rootDirectory + indexOutMap ведут к обоим исходным файлам"
            )
        } catch {
            check(false, "TorrentCreator.create(multi) упал: \(error)")
        }

        // Длинные совпадающие имена (200 байт UTF-8): дисамбигуация должна укладываться в <= 200 байт
        let longName = String(repeating: "a", count: 196) + ".txt" // ровно 200 байт
        let longFileA = dirA.appendingPathComponent(longName)
        let longFileB = dirB.appendingPathComponent(longName)
        do {
            try Data("Long A".utf8).write(to: longFileA)
            try Data("Long B".utf8).write(to: longFileB)
            let createdLong = try await TorrentCreator.create(from: [longFileA, longFileB], name: "LongMix")
            let parsedLong = try TorrentMetadataParser.parse(
                data: createdLong.torrentData,
                sourceKind: .torrentFile,
                policy: .production
            )
            let maxBytes = parsedLong.files.flatMap(\.pathComponents).map(\.utf8.count).max() ?? 0
            check(
                parsedLong.files.count == 2 && maxBytes <= TorrentPathPolicy.maxComponentBytes,
                "дисамбигуация 200-байтных имён сохраняет длину <= 200 UTF-8 байт (факт: \(maxBytes))"
            )
        } catch {
            check(false, "дисамбигуация длинных имён упала: \(error)")
        }
    }

    // MARK: - 5. Optimal piece lengths

    static func testOptimalPieceLengths() async {
        print("\n[5] Оптимальный размер куска (степень двойки)")
        let mib: Int64 = 1024 * 1024
        let gib: Int64 = 1024 * mib
        check(TorrentCreator.optimalPieceLength(for: 10 * mib) == 256 * 1024, "<256 MiB -> 256 KiB")
        check(TorrentCreator.optimalPieceLength(for: 300 * mib) == 512 * 1024, "<512 MiB -> 512 KiB")
        check(TorrentCreator.optimalPieceLength(for: 700 * mib) == 1024 * 1024, "<1 GiB -> 1 MiB")
        check(TorrentCreator.optimalPieceLength(for: 2 * gib) == 2 * 1024 * 1024, "<4 GiB -> 2 MiB")
        check(TorrentCreator.optimalPieceLength(for: 8 * gib) == 4 * 1024 * 1024, ">=4 GiB -> 4 MiB")
    }

    // MARK: - 6. Reject empty, 0-byte, symlink escape

    static func testValidationAndSymlinkRejection() async {
        print("\n[6] Защита: пустой выбор, 0 байт и побег симлинка")

        // Пустой выбор
        do {
            _ = try await TorrentCreator.create(from: [])
            check(false, "пустой выбор должен быть отклонён")
        } catch let error as TorrentCreatorError {
            check(error == .emptySelection, "пустой выбор отклонён с .emptySelection")
        } catch {
            check(false, "неожиданная ошибка пустого выбора: \(error)")
        }

        let tempDir = makeTempDir("security")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 0-байтный файл
        let emptyFile = tempDir.appendingPathComponent("empty.dat")
        FileManager.default.createFile(atPath: emptyFile.path, contents: Data())
        do {
            _ = try await TorrentCreator.create(from: [emptyFile])
            check(false, "0-байтный файл должен быть отклонён")
        } catch let error as TorrentCreatorError {
            check(error == .zeroTotalSize, "0-байтный файл отклонён с .zeroTotalSize")
        } catch {
            check(false, "неожиданная ошибка 0-байтного файла: \(error)")
        }

        // Симлинк внутри папки, указывающий наружу
        let outsideFile = tempDir.appendingPathComponent("secret-outside.txt")
        let innerFolder = tempDir.appendingPathComponent("shared-folder", isDirectory: true)
        let escapeLink = innerFolder.appendingPathComponent("escape.txt")
        do {
            try Data("top secret".utf8).write(to: outsideFile)
            try FileManager.default.createDirectory(at: innerFolder, withIntermediateDirectories: true)
            try Data("normal".utf8).write(to: innerFolder.appendingPathComponent("ok.txt"))
            try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)
        } catch {
            check(false, "не удалось создать симлинк для теста: \(error)")
            return
        }

        do {
            _ = try await TorrentCreator.create(from: [innerFolder])
            check(false, "симлинк наружу из папки должен быть отклонён")
        } catch let error as TorrentCreatorError {
            if case .symlinkEscape = error {
                check(true, "симлинк наружу из папки отклонён с .symlinkEscape")
            } else {
                check(false, "ожидался .symlinkEscape, получено: \(error)")
            }
        } catch {
            check(false, "неожиданная ошибка симлинка: \(error)")
        }

        // Прямой выбор симлинка на верхнем уровне
        do {
            _ = try await TorrentCreator.create(from: [escapeLink])
            check(false, "верхнеуровневый симлинк должен быть отклонён")
        } catch let error as TorrentCreatorError {
            if case .symlinkEscape = error {
                check(true, "верхнеуровневый симлинк отклонён с .symlinkEscape")
            } else {
                check(false, "ожидался .symlinkEscape, получено: \(error)")
            }
        } catch {
            check(false, "неожиданная ошибка верхнеуровневого симлинка: \(error)")
        }
    }

    // MARK: - 7. Peer parsing, activity phase & config options

    static func testPeerParsingActivityPhaseAndConfig() async {
        print("\n[7] Aria2PeerInfo, TorrentShareActivityPhase и опции конфигурации")

        // Aria2PeerInfo parsing
        let uploading = Aria2PeerInfo(dictionary: [
            "peerId": "abcd",
            "ip": "203.0.113.10",
            "port": "51413",
            "amChoking": "false",
            "peerChoking": "true",
            "downloadSpeed": "0",
            "uploadSpeed": "1048576",
            "seeder": "false"
        ])
        check(
            uploading != nil
                && uploading?.ip == "203.0.113.10"
                && uploading?.port == 51413
                && uploading?.isUploading == true
                && uploading?.isSeeder == false
                && uploading?.amChoking == false
                && uploading?.peerChoking == true,
            "Aria2PeerInfo распознаёт активного получателя (uploadSpeed > 0)"
        )

        let idlePeer = Aria2PeerInfo(dictionary: [
            "peerId": "idle",
            "ip": "198.51.100.5",
            "port": 6881,
            "downloadSpeed": 0,
            "uploadSpeed": 0,
            "seeder": false
        ])
        check(
            idlePeer != nil && idlePeer?.isUploading == false && idlePeer?.isSeeder == false,
            "Aria2PeerInfo распознаёт простаивающего пира (uploadSpeed == 0)"
        )

        let seederPeer = Aria2PeerInfo(dictionary: [
            "ip": "192.0.2.8",
            "port": "6882",
            "seeder": "true"
        ])
        check(
            seederPeer != nil && seederPeer?.isSeeder == true && seederPeer?.isUploading == false,
            "Aria2PeerInfo распознаёт сидера"
        )

        let missingIP = Aria2PeerInfo(dictionary: [
            "peerId": "noip",
            "port": "6881",
            "uploadSpeed": "512"
        ])
        check(missingIP == nil, "Aria2PeerInfo отклоняет запись без IP")

        // Activity phase checks
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        func makeItem(
            isSeederConfirmed: Bool = true,
            uploadedBytes: Int64 = 0,
            uploadSpeed: Double? = nil,
            peerCount: Int = 0,
            activeUploadPeers: Int = 0,
            lastUploadActivityAt: Date? = nil
        ) -> TorrentShareSessionItem {
            TorrentShareSessionItem(
                id: UUID(),
                displayName: "sample.mov",
                infoHash: "0123456789abcdef0123456789abcdef01234567",
                magnetURI: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
                torrentFileURL: URL(fileURLWithPath: "/tmp/sample.torrent"),
                totalSize: 1_000_000,
                fileCount: 1,
                autoStopAfterOneCopy: true,
                listenPort: 51413,
                privacy: TorrentPrivacyModes(requireEncryption: true, anonymousMode: true),
                state: .seeding,
                uploadedBytes: uploadedBytes,
                uploadSpeedBytesPerSec: uploadSpeed,
                peerCount: peerCount,
                isSeederConfirmed: isSeederConfirmed,
                createdAt: baseDate,
                errorMessage: nil,
                activeUploadPeerCount: activeUploadPeers,
                seederPeerCount: 0,
                lastUploadActivityAt: lastUploadActivityAt,
                aria2Status: "active"
            )
        }

        check(makeItem(isSeederConfirmed: false).activityPhase(at: baseDate) == .preparing,
              "activityPhase == .preparing пока isSeederConfirmed == false")
        check(makeItem(peerCount: 0).activityPhase(at: baseDate) == .waitingForPeers,
              "activityPhase == .waitingForPeers когда пиров нет")
        check(makeItem(peerCount: 2).activityPhase(at: baseDate) == .peersIdle,
              "activityPhase == .peersIdle когда есть пиры без отдачи")
        check(makeItem(uploadSpeed: 500_000, peerCount: 1).activityPhase(at: baseDate) == .uploading,
              "activityPhase == .uploading при uploadSpeed > 0")
        check(makeItem(peerCount: 1, activeUploadPeers: 1).activityPhase(at: baseDate) == .uploading,
              "activityPhase == .uploading при activeUploadPeerCount > 0")
        check(
            makeItem(uploadedBytes: 100_000, peerCount: 1, lastUploadActivityAt: baseDate)
                .activityPhase(at: baseDate.addingTimeInterval(5)) == .uploading,
            "activityPhase == .uploading если с последней отдачи прошло < 10с"
        )
        check(
            makeItem(uploadedBytes: 100_000, peerCount: 1, lastUploadActivityAt: baseDate)
                .activityPhase(at: baseDate.addingTimeInterval(10)) == .stalled,
            "activityPhase == .stalled если с последней отдачи прошло >= 10с"
        )

        // Configuration options (DHT6 + upload limit + privacy invariant)
        guard let endpoint = Aria2RPCEndpoint.make() else {
            check(false, "не удалось выделить тестовый RPC-порт")
            return
        }
        let lines = TorrentShareSessionManager.configurationLines(
            endpoint: endpoint,
            listenPort: 51413,
            dhtPort: 51414,
            dhtFilePath: "/tmp/dht.dat",
            autoStopAfterOneCopy: true,
            privacy: TorrentPrivacyModes(requireEncryption: true, anonymousMode: true),
            enableDHT6: true,
            dht6FilePath: "/tmp/dht6.dat",
            uploadLimitBytesPerSecond: 2_097_152
        )
        check(
            lines.contains("enable-dht6=true")
                && lines.contains("dht-entry-point6=router.bittorrent.com:6881")
                && lines.contains("dht-file-path6=/tmp/dht6.dat")
                && lines.contains("max-overall-upload-limit=2097152")
                && lines.contains("bt-enable-lpd=false"),
            "configurationLines включает DHT6, лимит отдачи и сохраняет bt-enable-lpd=false"
        )
    }

    // MARK: - 8. Real local loopback seeding with aria2c

    @MainActor
    static func testLiveLocalSeeding() async {
        print("\n[8] Реальная локальная раздача через aria2c (RPC + isSeeder + чистая остановка)")

        let aria2URL = locateAria2()
        guard let aria2URL else {
            check(false, "aria2c не найден на машине (проверьте /opt/homebrew/bin/aria2c)")
            return
        }
        print("  INFO: используется aria2c: \(aria2URL.path)")

        let tempDir = makeTempDir("live-seed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payloadFile = tempDir.appendingPathComponent("seed-1mib.bin")
        let payloadSize = 1024 * 1024 // 1 MiB
        do {
            try deterministicBytes(count: payloadSize, seed: 0x77).write(to: payloadFile)
        } catch {
            check(false, "не удалось создать 1 MiB файл: \(error)")
            return
        }

        let sharesRoot = tempDir.appendingPathComponent("torrent-shares", isDirectory: true)
        let dhtFile = tempDir.appendingPathComponent("torrents/dht.dat", isDirectory: false)

        let manager = TorrentShareSessionManager(
            locator: { aria2URL },
            sharesRoot: sharesRoot,
            dhtFileURL: dhtFile,
            defaultTrackers: []
        )

        do {
            let item = try await manager.createAndSeed(
                from: [payloadFile],
                autoStopAfterOneCopy: true,
                trackers: []
            )
            check(item.state == .seeding, "сессия перешла в состояние .seeding")
            check(manager.activeSessionsCount == 1, "activeSessionsCount == 1")
            check(manager.isSleepPrevented, "SleepPreventer активен во время раздачи")
            check(FileManager.default.fileExists(atPath: item.torrentFileURL.path), "файл .torrent сохранён в приватном каталоге")

            // Проверка прав доступа 0600 на .torrent и 0700 на каталог сессии
            let fileAttrs = try? FileManager.default.attributesOfItem(atPath: item.torrentFileURL.path)
            let filePerm = (fileAttrs?[.posixPermissions] as? NSNumber)?.intValue
            check(filePerm == 0o600, "права на .torrent == 0600 (факт: \(String(format: "%o", filePerm ?? 0)))")

            let dirAttrs = try? FileManager.default.attributesOfItem(
                atPath: item.torrentFileURL.deletingLastPathComponent().path
            )
            let dirPerm = (dirAttrs?[.posixPermissions] as? NSNumber)?.intValue
            check(dirPerm == 0o700, "права на каталог сессии == 0700 (факт: \(String(format: "%o", dirPerm ?? 0)))")

            // Ждём подтверждения RPC isSeeder == true (обычно 1-2с)
            var confirmedSeeder = false
            for _ in 0..<15 {
                if let current = manager.sessions.first(where: { $0.id == item.id }),
                   current.isSeederConfirmed {
                    confirmedSeeder = true
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            check(confirmedSeeder, "aria2c RPC подтвердил режим раздачи (isSeeder == true) на исходном файле без копирования")

            let runDir = item.torrentFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("run", isDirectory: true)

            // Останавливаем раздачу
            await manager.stop(sessionID: item.id)

            let stoppedItem = manager.sessions.first(where: { $0.id == item.id })
            check(stoppedItem?.state == .stopped, "после stop() состояние == .stopped")
            check(manager.activeSessionsCount == 0, "activeSessionsCount == 0 после остановки")
            check(!manager.isSleepPrevented, "SleepPreventer освобождён после остановки")
            check(!FileManager.default.fileExists(atPath: runDir.path), "временный каталог run/ (с aria2.conf) удалён")

            // Убираем сессию из списка
            let removed = manager.removeSession(sessionID: item.id)
            check(removed && manager.sessions.isEmpty, "removeSession() очищает список и каталог сессии")
            check(
                !FileManager.default.fileExists(atPath: item.torrentFileURL.path),
                "каталог сессии удалён после removeSession()"
            )
            // Исходный файл пользователя не тронут
            check(
                FileManager.default.fileExists(atPath: payloadFile.path),
                "исходный файл пользователя остался нетронутым"
            )
        } catch {
            manager.shutdownAll()
            check(false, "живой тест раздачи упал: \(error)")
        }
    }

    // MARK: - Utilities

    static func makeTempDir(_ suffix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-verify11g-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func deterministicBytes(count: Int, seed: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var state: UInt32 = UInt32(seed) &* 2654435761 &+ 1
        for i in 0..<count {
            state = state &* 1664525 &+ 1013904223
            bytes[i] = UInt8((state >> 24) & 0xFF)
        }
        return Data(bytes)
    }

    static func locateAria2() -> URL? {
        if let current = Aria2Locator.currentExecutableURL() {
            return current
        }
        for path in ["/opt/homebrew/bin/aria2c", "/usr/local/bin/aria2c"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}
