import AppKit
import Foundation

/// verify-10: BitTorrent — magnet, bencode, безопасные пути, выбор файлов,
/// очередь, пауза/продолжение, история, RPC-конфиг и отсутствие секретов.
@main
struct Verify10 {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        section("SHA-1 и info hash")
        verifySHA1(check)

        section("Bencode: корректные и повреждённые метаданные")
        verifyBencode(check)

        section("Magnet-ссылки и сетевые адреса")
        verifyMagnet(check)

        section("Пути, коллизии, Unicode и лимиты")
        verifyPaths(check)

        section("Дерево и выбор файлов")
        verifySelection(check)

        section("Интерфейс добавления: метаданные, отмена, подтверждение")
        await verifyViewModel(check)

        section("История, paused и обратная совместимость")
        verifyPersistence(check)

        section("Настройки и семантика лимитов")
        verifySettings(check)

        section("RPC, конфиг aria2 и аргументы процессов")
        verifyRPCAndArguments(check)

        section("Приватное хранилище сессий")
        verifySessionStore(check)

        section("Очередь: раздельные слоты, пауза, отмена")
        await verifyQueue(check)

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 10 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    private static func section(_ title: String) {
        print("================================================================")
        print("— \(title)")
        print("================================================================")
    }

    // MARK: - Fixtures

    private struct TorrentFixture {
        let data: Data
        let infoHash: String
        let rawName: String
    }

    private static func bstr(_ value: String) -> Data {
        bstr(Data(value.utf8))
    }

    private static func bstr(_ value: Data) -> Data {
        Data("\(value.count):".utf8) + value
    }

    private static func bint(_ value: Int64) -> Data {
        Data("i\(value)e".utf8)
    }

    private static func blist(_ values: [Data]) -> Data {
        Data("l".utf8) + values.reduce(Data(), +) + Data("e".utf8)
    }

    private static func bdict(_ values: [String: Data]) -> Data {
        var output = Data("d".utf8)
        for key in values.keys.sorted() {
            output += bstr(key) + values[key]!
        }
        return output + Data("e".utf8)
    }

    private static func makeTorrent(
        name: String,
        files: [(path: [String], data: Data)],
        pieceLength: Int = 16384,
        privateFlag: Bool = false,
        announce: String? = nil
    ) -> TorrentFixture {
        let blob = files.reduce(Data(), { $0 + $1.data })
        var pieceHashes = Data()
        var offset = 0
        while offset < blob.count {
            let end = min(offset + pieceLength, blob.count)
            pieceHashes += Data(InsecureSHA1.digest(blob.subdata(in: offset..<end)))
            offset = end
        }

        var info: [String: Data] = [
            "name": bstr(name),
            "piece length": bint(Int64(pieceLength)),
            "pieces": bstr(pieceHashes)
        ]
        if privateFlag {
            info["private"] = bint(1)
        }
        if files.count == 1, files[0].path.isEmpty {
            info["length"] = bint(Int64(files[0].data.count))
        } else {
            info["files"] = blist(files.map { file in
                bdict([
                    "length": bint(Int64(file.data.count)),
                    "path": blist(file.path.map(bstr))
                ])
            })
        }
        let infoBytes = bdict(info)
        var root: [String: Data] = ["info": infoBytes]
        if let announce {
            root["announce"] = bstr(announce)
        }
        return TorrentFixture(
            data: bdict(root),
            infoHash: InsecureSHA1.hexDigest(infoBytes),
            rawName: name
        )
    }

    private static func makeMetadata(
        files: [(path: [String], data: Data)] = [
            (["a.txt"], Data(repeating: 0x41, count: 100)),
            (["c.md"], Data(repeating: 0x43, count: 40)),
            (["sub", "b.bin"], Data(repeating: 0x42, count: 200))
        ],
        name: String = "TestTorrent",
        privateFlag: Bool = false,
        policy: TorrentNetworkPolicy = .debugForTesting
    ) -> TorrentMetadata {
        let fixture = makeTorrent(name: name, files: files, privateFlag: privateFlag)
        return try! TorrentMetadataParser.parse(
            data: fixture.data,
            sourceKind: .torrentFile,
            policy: policy
        )
    }

    private static func makeJobInfo(
        metadata: TorrentMetadata,
        selected: [Int]? = nil
    ) -> TorrentJobInfo {
        let raw = metadata.files.map { ($0.pathComponents, $0.length) }
        let made = try! TorrentPathPolicy.makePlan(
            torrentName: metadata.controlName,
            controlName: metadata.controlName,
            rawFiles: raw,
            isMultiFile: metadata.isMultiFile
        )
        return TorrentJobInfo(
            metadata: metadata,
            selectedIndices: (selected ?? metadata.files.map(\.index)).sorted(),
            output: made.plan
        )
    }

    // MARK: - SHA-1

    private static func verifySHA1(_ check: (Bool, String) -> Void) {
        check(
            InsecureSHA1.hexDigest(Data("abc".utf8))
                == "a9993e364706816aba3e25717850c26c9cd0d89d",
            "1. SHA-1 соответствует эталонному вектору"
        )
        let info = Data("d6:lengthi3e4:name1:T12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrst7:privatei0ee".utf8)
        check(
            InsecureSHA1.hexDigest(info) == "a66b8f4d5587f393a9797985e2451fb19eadc35e",
            "2. Info hash известного словаря совпадает"
        )
    }

    // MARK: - Bencode

    private static func verifyBencode(_ check: (Bool, String) -> Void) {
        let single = makeTorrent(name: "Solo", files: [([], Data("hello".utf8))])
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: single.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            check(metadata.files.count == 1 && metadata.files[0].length == 5,
                  "3. Однофайловый торрент разобран")
            check(metadata.infoHash == single.infoHash,
                  "4. Info hash совпал с расчётным")
            check(!metadata.isMultiFile && metadata.controlName == "Solo",
                  "5. Control-имя сохранено")
        } catch {
            check(false, "3. Однофайловый торрент: \(error)")
        }

        let multi = makeTorrent(
            name: "Folder",
            files: [
                (["one.txt"], Data("1".utf8)),
                (["dir", "two.txt"], Data("22".utf8))
            ]
        )
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: multi.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            check(metadata.isMultiFile && metadata.files.count == 2,
                  "6. Многофайловый торрент разобран")
            check(metadata.files[1].pathComponents == ["dir", "two.txt"],
                  "7. Вложенный путь сохранён")
        } catch {
            check(false, "6. Многофайловый торрент: \(error)")
        }

        let privateTorrent = makeTorrent(
            name: "Private",
            files: [([], Data("x".utf8))],
            privateFlag: true
        )
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: privateTorrent.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            check(metadata.isPrivate, "7a. Private-флаг прочитан")
        } catch {
            check(false, "7a. Private-флаг: \(error)")
        }

        let overflowInfo = bdict([
            "name": bstr("Overflow"),
            "piece length": bint(16384),
            "pieces": bstr(Data()),
            "files": blist([
                bdict(["length": bint(Int64.max), "path": blist([bstr("a")])]),
                bdict(["length": bint(Int64.max), "path": blist([bstr("b")])])
            ])
        ])
        let overflowTorrent = bdict(["info": overflowInfo])
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: overflowTorrent,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
        }, "7b. Переполнение суммарного размера отклонено")

        let tooManyFiles = (1...10_001).map { index in
            bdict(["length": bint(0), "path": blist([bstr("f\(index)")])])
        }
        let manyInfo = bdict([
            "name": bstr("Many"),
            "piece length": bint(16384),
            "pieces": bstr(Data()),
            "files": blist(tooManyFiles)
        ])
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: bdict(["info": manyInfo]),
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
        }, "7c. Слишком много файлов отклонено")

        let deepPath = (1...33).map { "d\($0)" }
        let deepTorrent = makeTorrent(
            name: "Deep",
            files: [(deepPath, Data("x".utf8))]
        )
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: deepTorrent.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
        }, "7d. Слишком глубокая директория отклонена")

        let truncated = single.data.prefix(single.data.count - 3)
        check(throwsTorrent { _ = try TorrentMetadataParser.parse(
            data: Data(truncated),
            sourceKind: .torrentFile,
            policy: .debugForTesting
        ) }, "8. Обрезанные метаданные отклонены")

        check(throwsTorrent { _ = try BencodeParser.parse(Data("li1ee".utf8)) },
              "9. Корневой не-словарь отклонён")

        check(throwsTorrent { _ = try BencodeParser.parse(single.data + Data("x".utf8)) },
              "10. Лишние данные после bencode отклонены")

        check(throwsTorrent { _ = try BencodeParser.parse(Data("d1:ai999999999999999999999e e".utf8)) },
              "11. Переполнение целого отклонено")

        let deep = Data((String(repeating: "l", count: 40) + String(repeating: "e", count: 40)).utf8)
        check(throwsTorrent { _ = try BencodeParser.parse(deep) },
              "12. Слишком глубокая вложенность отклонена")
    }

    private static func throwsTorrent(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch {
            return true
        }
    }

    // MARK: - Magnet

    private static func verifyMagnet(_ check: (Bool, String) -> Void) {
        let hash = "10bb5e2866451bc6c0204cebe90e3f33ef94eb5b"
        do {
            let magnet = try TorrentMagnet.parse(
                "magnet:?xt=urn:btih:\(hash.uppercased())&dn=Test",
                policy: .debugForTesting
            )
            check(magnet.infoHash == hash, "13. Hex info hash нормализован")
            check(magnet.historyURI == "magnet:?xt=urn%3Abtih%3A\(hash)&dn=Test",
                  "14. history URI не содержит трекеров")
        } catch {
            check(false, "13. Hex magnet: \(error)")
        }

        do {
            let magnet = try TorrentMagnet.parse(
                "magnet:?xt=urn:btih:CC5V4KDGIUN4NQBAJTV6SDR7GPXZJ223",
                policy: .debugForTesting
            )
            check(magnet.infoHash == "10bb5e2866451bc6c0204cebe90e3f33ef94eb5b",
                  "15. Base32 info hash декодирован")
        } catch {
            check(false, "15. Base32 magnet: \(error)")
        }

        check(throwsTorrent {
            _ = try TorrentMagnet.parse("magnet:?dn=noxt", policy: .debugForTesting)
        }, "16. Magnet без xt отклонён")

        check(throwsTorrent {
            _ = try TorrentMagnet.parse(
                "magnet:?xt=urn:btmh:1220" + String(repeating: "a", count: 64),
                policy: .debugForTesting
            )
        }, "17. BitTorrent v2 без BTIH отклонён")

        check(throwsTorrent {
            _ = try TorrentMagnet.parse(
                "magnet:?xt=urn:btih:xyz",
                policy: .debugForTesting
            )
        }, "18. Некорректный info hash отклонён")

        do {
            let raw = "magnet:?xt=urn:btih:\(hash)&tr=http%3A%2F%2F127.0.0.1%3A6969%2Fannounce"
            let production = try TorrentMagnet.parse(raw, policy: .production)
            check(production.trackers.isEmpty && !production.warnings.isEmpty,
                  "19. Локальный трекер отфильтрован в production")
            let debug = try TorrentMagnet.parse(raw, policy: .debugForTesting)
            check(debug.trackers.count == 1, "20. Тестовый режим допускает loopback")
            check(!debug.historyURI.contains("127.0.0.1"),
                  "21. history URI не содержит локальный трекер")
        } catch {
            check(false, "19. Фильтрация трекера: \(error)")
        }

        let localSeed = makeTorrent(name: "Seed", files: [([], Data("x".utf8))])
        let parsedSeed = try! BencodeParser.parse(localSeed.data)
        let infoRange = parsedSeed.infoRange!
        let realInfo = localSeed.data.subdata(in: infoRange.lowerBound..<infoRange.upperBound)
        let localSeedTorrent = bdict([
            "info": realInfo,
            "url-list": bstr("http://127.0.0.1:8080/file")
        ])
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: localSeedTorrent,
                sourceKind: .torrentFile,
                policy: .production
            )
        }, "23a. Локальный web seed отклонён")

        let retrackerTorrent = bdict([
            "info": realInfo,
            "announce": bstr("http://tracker.example.com/announce"),
            "announce-list": blist([
                blist([bstr("http://tracker.example.com/announce")]),
                blist([bstr("http://retracker.local/announce")])
            ])
        ])
        do {
            _ = try TorrentMetadataParser.parse(
                data: retrackerTorrent,
                sourceKind: .torrentFile,
                policy: .production
            )
            check(true, "23b. Стандартный retracker.local в announce-list допускается")
        } catch {
            check(false, "23b. Стандартный retracker.local отклонён: \(error)")
        }

        let loopbackTrackerTorrent = bdict([
            "info": realInfo,
            "announce": bstr("http://127.0.0.1:6969/announce")
        ])
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: loopbackTrackerTorrent,
                sourceKind: .torrentFile,
                policy: .production
            )
        }, "23c. Loopback-трекер в .torrent по-прежнему отклонён")

        let dhtAndWssTorrent = bdict([
            "info": realInfo,
            "announce": bstr(""),
            "announce-list": blist([
                blist([bstr("wss://tracker.openwebtorrent.com")]),
                blist([bstr("http://tracker.example.com/announce")])
            ])
        ])
        do {
            _ = try TorrentMetadataParser.parse(
                data: dhtAndWssTorrent,
                sourceKind: .torrentFile,
                policy: .production
            )
            check(true, "23d. Пустой announce (DHT-only) и wss:// WebTorrent-трекер допускаются")
        } catch {
            check(false, "23d. Пустой announce / wss:// отклонён: \(error)")
        }

        let cp1251Name = "Привет.bin".data(using: .windowsCP1251)!
        let cp1251Info = bdict([
            "name": bstr(cp1251Name),
            "piece length": bint(16384),
            "pieces": bstr(Data(InsecureSHA1.digest(Data("x".utf8)))),
            "length": bint(1)
        ])
        do {
            let parsedCP = try TorrentMetadataParser.parse(
                data: bdict(["info": cp1251Info]),
                sourceKind: .torrentFile,
                policy: .production
            )
            check(parsedCP.name == "Привет.bin", "23e. Старый торрент в CP1251 корректно декодирован")
        } catch {
            check(false, "23e. CP1251 торрент не разобрался: \(error)")
        }

        let v2OnlyInfo = bdict([
            "name": bstr("V2Only"),
            "piece length": bint(16384),
            "meta version": bint(2),
            "file tree": bdict([:])
        ])
        do {
            _ = try TorrentMetadataParser.parse(
                data: bdict(["info": v2OnlyInfo]),
                sourceKind: .torrentFile,
                policy: .production
            )
            check(false, "23f. Чистый BitTorrent v2 должен отклоняться")
        } catch TorrentParseError.unsupported(let detail) {
            check(detail.contains("v2"), "23f. Чистый BitTorrent v2 выдаёт понятную ошибку unsupported")
        } catch {
            check(false, "23f. Неожиданная ошибка для BitTorrent v2: \(error)")
        }

        do {
            let magnet = try TorrentMagnet.parse(
                "magnet:?xt=urn:btih:\(hash)&tr=http%3A%2F%2Ftracker.example%2Fannounce%3Fpasskey%3DSECRET",
                policy: .production
            )
            check(magnet.sanitizedURI.contains("SECRET"),
                  "22. Трекер с passkey доступен только в памяти")
            check(!magnet.historyURI.contains("SECRET") && !magnet.historyURI.contains("tracker"),
                  "23. Passkey не попадает в history URI")
        } catch {
            check(false, "22. Passkey magnet: \(error)")
        }
    }

    // MARK: - Paths

    private static func verifyPaths(_ check: (Bool, String) -> Void) {
        let traversal = makeTorrent(
            name: "Bad",
            files: [(["..", "escape.txt"], Data("x".utf8))]
        )
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: traversal.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
        }, "24. Path traversal отклонён")

        let absolute = makeTorrent(
            name: "Bad",
            files: [(["/absolute.txt"], Data("x".utf8))]
        )
        check(throwsTorrent {
            _ = try TorrentMetadataParser.parse(
                data: absolute.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
        }, "25. Абсолютный путь отклонён")

        let collisions = makeTorrent(
            name: "Case",
            files: [
                (["A.txt"], Data("1".utf8)),
                (["a.TXT"], Data("2".utf8))
            ]
        )
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: collisions.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            let made = try TorrentPathPolicy.makePlan(
                torrentName: metadata.controlName,
                controlName: metadata.controlName,
                rawFiles: metadata.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: true
            )
            let paths = made.plan.relativePaths.values.map { $0.lowercased() }
            check(Set(paths).count == paths.count,
                  "26. Коллизии имён без учёта регистра устранены")
        } catch {
            check(false, "26. Коллизии: \(error)")
        }

        let long = String(repeating: "ж", count: 300)
        let longTorrent = makeTorrent(
            name: "Long",
            files: [([long + ".txt"], Data("x".utf8))]
        )
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: longTorrent.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            let made = try TorrentPathPolicy.makePlan(
                torrentName: metadata.controlName,
                controlName: metadata.controlName,
                rawFiles: metadata.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: true
            )
            let component = made.plan.relativePaths[1]!.split(separator: "/").last.map(String.init) ?? ""
            check(component.utf8.count <= TorrentPathPolicy.maxComponentBytes,
                  "27. Длинное имя усечено до безопасной длины")
            check(!metadata.warnings.isEmpty,
                  "28. Об усечении сообщено предупреждением")
        } catch {
            check(false, "27. Длинное имя: \(error)")
        }

        check(throwsTorrent {
            try TorrentPathPolicy.validateRelativeOutputPath("../escape")
        }, "29. Относительный путь с .. отклонён")
        check(throwsTorrent {
            try TorrentPathPolicy.validateRelativeOutputPath("/absolute")
        }, "30. Абсолютный относительный путь отклонён")

        let root = URL(fileURLWithPath: "/tmp/dd-root", isDirectory: true)
        let inside = root.appendingPathComponent("a/b")
        let outside = URL(fileURLWithPath: "/tmp/dd-root-other/a")
        check(TorrentDownloadEngine.isContained(inside, in: root),
              "31. Путь внутри корня подтверждён")
        check(!TorrentDownloadEngine.isContained(outside, in: root),
              "32. Путь вне корня отклонён")

        let weird = makeTorrent(name: "Bad:Name", files: [(["sub", "f.txt"], Data("x".utf8))])
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: weird.data,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            let made = try TorrentPathPolicy.makePlan(
                torrentName: metadata.controlName,
                controlName: metadata.controlName,
                rawFiles: metadata.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: true
            )
            check(made.plan.rootName == "Bad_Name" && made.plan.controlName == "Bad:Name",
                  "33. Выходное имя и control-имя различаются безопасно")
        } catch {
            check(false, "33. Control-имя: \(error)")
        }
    }

    // MARK: - Selection

    private static func verifySelection(_ check: (Bool, String) -> Void) {
        let metadata = makeMetadata()
        let info = makeJobInfo(metadata: metadata, selected: [1, 3])
        check(info.selectedFileCount == 2 && info.selectedSize == 300,
              "34. Выбор файлов и суммарный размер")
        check(info.allFilesSelected == false, "35. Неполный выбор распознан")

        let tree = TorrentTreeBuilder.build(metadata: metadata)
        check(tree.contains(where: { $0.isDirectory && $0.name == "sub" }),
              "36. Корневая директория построена")
        let directory = tree.first { $0.isDirectory }
        check(directory?.fileIndices == [3],
              "37. Выбор директории возвращает её файлы")
        check(tree.reduce(Int64(0)) { $0 + $1.totalSize } == 340,
              "38. Размер дерева совпадает с суммой файлов")
    }

    // MARK: - ViewModel

    @MainActor
    private static func verifyViewModel(_ check: @MainActor (Bool, String) -> Void) async {
        let metadata = makeMetadata()
        let fixture = makeTorrent(
            name: metadata.controlName,
            files: metadata.files.map { ($0.pathComponents, Data(repeating: 0x41, count: Int($0.length))) }
        )
        let result = TorrentMetadataResult(metadata: metadata, torrentData: fixture.data)
        let service = FakeTorrentMetadataService(mode: .success(result))
        let registry = ProviderRegistry(registerBuiltIns: false)
        let viewModel = LinkDownloadViewModel(
            registry: registry,
            torrentService: service,
            torrentPolicy: .debugForTesting
        )
        viewModel.destinationDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        viewModel.linkText = "magnet:?xt=urn:btih:\(metadata.infoHash)&dn=Test"
        await viewModel.resolveCurrentLink()

        check(viewModel.phase == .resolved && viewModel.torrentMetadata != nil,
              "39. Magnet-метаданные получены")
        check(viewModel.canDownload && viewModel.torrentSelectedCount == 3,
              "40. По умолчанию выбраны все файлы")
        check(service.calls == 1, "41. Метаданные запрошены один раз")

        let requests = viewModel.buildDownloadRequests()
        check(requests.count == 1
                && requests[0].engineID == .torrent
                && requests[0].torrent?.selectedIndices == [1, 2, 3]
                && requests[0].torrentData != nil,
              "42. Задание создаётся только с выбранными файлами")
        check(requests[0].metadata["infoHash"] == metadata.infoHash,
              "43. Info hash сохранён в безопасных метаданных")
        check(!(requests[0].metadata.values.joined().contains("tr=")),
              "44. В историю не попадают трекеры")

        viewModel.selectNoTorrentFiles()
        check(!viewModel.canDownload && viewModel.buildDownloadRequests().isEmpty,
              "45. Без выбранных файлов скачивание запрещено")
        viewModel.selectAllTorrentFiles()
        viewModel.toggleTorrentFile(2)
        check(viewModel.torrentSelectedCount == 2 && viewModel.torrentSelectedSize == 300,
              "46. Снятие одного файла меняет размер")

        let invalid = FakeTorrentMetadataService(mode: .failure(.noSources))
        let invalidVM = LinkDownloadViewModel(
            registry: registry,
            torrentService: invalid,
            torrentPolicy: .debugForTesting
        )
        invalidVM.linkText = "magnet:?dn=broken"
        await invalidVM.resolveCurrentLink()
        check(invalidVM.phase != .resolved && invalidVM.torrentMetadata == nil,
              "47. Некорректная magnet-ссылка отклонена")
        check(invalid.calls == 0, "48. Сеть не вызывается для некорректного magnet")

        // Локальный .torrent: разбор без сети.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify10-\(UUID().uuidString).torrent")
        try? fixture.data.write(to: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileService = FakeTorrentMetadataService(mode: .failure(.noSources))
        let fileVM = LinkDownloadViewModel(
            registry: registry,
            torrentService: fileService,
            torrentPolicy: .debugForTesting
        )
        fileVM.loadTorrentFile(scratch)
        check(fileVM.phase == .resolved && fileVM.torrentSelectedCount == 3,
              "49. Локальный .torrent разобран без сети")
        check(fileService.calls == 0, "50. Для .torrent сеть не используется")

        // Отмена получения метаданных.
        let hanging = FakeTorrentMetadataService(mode: .hang)
        let cancelVM = LinkDownloadViewModel(
            registry: registry,
            torrentService: hanging,
            torrentPolicy: .debugForTesting
        )
        cancelVM.linkText = "magnet:?xt=urn:btih:\(metadata.infoHash)"
        cancelVM.startResolve()
        try? await Task.sleep(nanoseconds: 150_000_000)
        cancelVM.cancelTorrentFetch()
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(cancelVM.phase == .idle && cancelVM.torrentMetadata == nil,
              "51. Получение метаданных отменяется")
    }

    private final class FakeTorrentMetadataService: TorrentMetadataFetching, @unchecked Sendable {
        enum Mode {
            case success(TorrentMetadataResult)
            case failure(TorrentMetadataError)
            case hang
        }

        private let mode: Mode
        private let callCount = Locked(0)

        init(mode: Mode) {
            self.mode = mode
        }

        var calls: Int {
            callCount.withLock { $0 }
        }

        func fetch(
            magnet: TorrentMagnet,
            timeout: TimeInterval
        ) async throws -> TorrentMetadataResult {
            callCount.withLock { $0 += 1 }
            switch mode {
            case .success(let result):
                return result
            case .failure(let error):
                throw error
            case .hang:
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw TorrentMetadataError.cancelled
            }
        }
    }

    // MARK: - Persistence

    private static func verifyPersistence(_ check: (Bool, String) -> Void) {
        let metadata = makeMetadata()
        let info = makeJobInfo(metadata: metadata, selected: [1, 3])
        var job = DownloadJob(
            accountID: "torrent",
            remoteName: "",
            providerID: .torrent,
            engineID: .torrent,
            resourceType: .torrent,
            sourcePath: "torrent:\(metadata.infoHash)",
            name: metadata.name,
            isDirectory: metadata.isMultiFile,
            destinationURL: URL(fileURLWithPath: "/tmp/TestTorrent", isDirectory: true),
            expectedSize: info.selectedSize,
            allowOverwrite: false,
            metadata: [
                "infoHash": metadata.infoHash,
                "torrentSource": "torrentFile"
            ],
            torrent: info
        )
        job.status = .paused
        job.bytesDownloaded = 120

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify10-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadHistoryStore(fileURL: directory.appendingPathComponent("history.json"))
        do {
            try store.save([job])
            let raw = try String(contentsOf: store.fileURL, encoding: .utf8)
            check(!raw.contains("passkey") && !raw.contains("rpc-secret") && !raw.contains("tr="),
                  "52. История не содержит passkey, RPC-секретов и трекеров")
            let loaded = store.load()
            check(loaded.count == 1 && loaded[0].status == .paused,
                  "53. Приостановленное задание переживает перезапуск")
            check(loaded[0].torrent?.selectedIndices == [1, 3]
                    && loaded[0].torrent?.output.controlName == metadata.controlName,
                  "54. Выбор файлов и control-имя восстановлены")
        } catch {
            check(false, "52. История: \(error)")
        }

        let legacy = """
        [{"id":"\(UUID().uuidString)","accountID":"http","remoteName":"","providerID":"http","engineID":"aria2","resourceType":"file","sourcePath":"https://example.com/a","name":"a","isDirectory":false,"localPath":"/tmp/a","status":"interrupted","metadata":{}}]
        """
        let legacyURL = directory.appendingPathComponent("legacy.json")
        try? Data(legacy.utf8).write(to: legacyURL)
        let legacyJobs = DownloadHistoryStore(fileURL: legacyURL).load()
        check(legacyJobs.count == 1 && legacyJobs[0].torrent == nil,
              "55. Старые записи истории совместимы")
    }

    // MARK: - Settings

    private static func verifySettings(_ check: (Bool, String) -> Void) {
        let suite = "DownDone.verify10.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let defaultSettings = TorrentSettings.load(defaults: defaults)
        check(defaultSettings.maxConcurrentDownloads == 1
                && defaultSettings.downloadLimitBytesPerSecond == nil
                && defaultSettings.uploadLimitBytesPerSecond == nil,
              "56. Настройки по умолчанию: 1 торрент, без лимитов")

        var settings = defaultSettings
        settings.maxDownloadKBps = 512
        settings.maxUploadKBps = 0
        settings.maxConcurrentDownloads = 9
        settings.save(defaults: defaults)
        let loaded = TorrentSettings.load(defaults: defaults)
        check(loaded.maxDownloadKBps == 512
                && loaded.downloadLimitBytesPerSecond == 524_288
                && loaded.uploadLimitBytesPerSecond == nil,
              "57. 0 КБ/с означает «без ограничения», а не запрет отдачи")
        check(loaded.maxConcurrentDownloads == TorrentSettings.maximumConcurrentDownloads,
              "58. Параллельность ограничена сверху")
        check(loaded.requirePeerEncryption && loaded.anonymousMode,
              "Оба режима приватности включены по умолчанию")
        settings.requirePeerEncryption = false
        settings.anonymousMode = false
        settings.save(defaults: defaults)
        check(TorrentSettings.load(defaults: defaults).privacyModes == settings.privacyModes,
              "Явное отключение обоих режимов сохраняется")

        check(!TorrentSettings.privacyNoticeAcknowledged(defaults: defaults),
              "59. Уведомление о приватности не подтверждено по умолчанию")
        TorrentSettings.acknowledgePrivacyNotice(defaults: defaults)
        check(TorrentSettings.privacyNoticeAcknowledged(defaults: defaults),
              "60. Уведомление подтверждается один раз")
    }

    // MARK: - RPC and arguments

    private static func verifyRPCAndArguments(_ check: (Bool, String) -> Void) {
        guard let endpointA = Aria2RPCEndpoint.make(),
              let endpointB = Aria2RPCEndpoint.make() else {
            check(false, "61. Локальный RPC endpoint")
            return
        }
        check(endpointA.rpcURL.host == "127.0.0.1"
                && endpointA.secret.count == 64
                && endpointA.secret != endpointB.secret,
              "61. RPC только loopback, секрет случайный")
        check(endpointA.rpcURL.scheme == "http" && endpointA.rpcURL.port != nil,
              "62. RPC URL корректен")

        let statusDictionary: [String: Any] = [
            "gid": "abc", "status": "active", "totalLength": "1000",
            "completedLength": "400", "downloadSpeed": "100",
            "uploadSpeed": "20", "connections": "3", "numSeeders": "2",
            "seeder": "false", "verifiedLength": "0",
            "verifyIntegrityPending": "true", "infoHash": "aa",
            "files": [
                ["index": "1", "length": "600", "completedLength": "300", "selected": "true"],
                ["index": "2", "length": "400", "completedLength": "100", "selected": "false"]
            ]
        ]
        let status = Aria2TorrentStatus(dictionary: statusDictionary)
        check(status?.connections == 3 && status?.seeders == 2,
              "63. Статус пиров/сидов разобран")
        check(status?.completedLength(forSelected: [1]) == 300,
              "64. Прогресс считается по выбранным файлам")

        let settings = TorrentSettings(maxDownloadKBps: 1024, maxUploadKBps: 0)
        let lines = TorrentRuntimeConfiguration.configurationLines(
            endpoint: endpointA,
            sessionPath: "/tmp/session",
            listenPort: 6881,
            dhtPort: 6882,
            isPrivate: false,
            settings: settings
        )
        let text = lines.joined(separator: "\n")
        check(text.contains("enable-rpc=true")
                && text.contains("rpc-listen-all=false")
                && !text.contains("all-proxy")
                && !text.contains("load-cookies"),
              "65. Конфиг RPC не использует HTTP-прокси и cookies")
        check(text.contains("seed-time=0") && text.contains("seed-ratio=0"),
              "66. Раздача останавливается после скачивания")
        check(text.contains("max-overall-download-limit=1048576")
                && !text.contains("max-overall-upload-limit"),
              "67. Лимит скачивания применяется, 0 не отключает отдачу")
        check(text.contains("enable-dht=true") && text.contains("enable-peer-exchange=true"),
              "68. DHT/PEX включены для публичного торрента")
        let privateText = TorrentRuntimeConfiguration.configurationLines(
            endpoint: endpointA,
            sessionPath: "/tmp/session",
            listenPort: 6881,
            dhtPort: 6882,
            isPrivate: true,
            settings: settings
        ).joined(separator: "\n")
        check(privateText.contains("enable-dht=false")
                && privateText.contains("enable-peer-exchange=false"),
              "69. Private-торрент не использует DHT/PEX")

        let metadata = makeMetadata()
        let info = makeJobInfo(metadata: metadata, selected: [1, 3])
        let args = TorrentDownloadEngine.arguments(
            configurationPath: "/tmp/aria2.conf",
            torrentPath: "/tmp/source.torrent",
            destinationDirectory: URL(fileURLWithPath: "/tmp/out", isDirectory: true),
            gid: "abcdef0123456789",
            selection: [1, 3],
            plan: info.output,
            isResume: true
        )
        let argsText = args.joined(separator: " ")
        check(argsText.contains("--select-file=1,3")
                && argsText.contains("--index-out=1=")
                && argsText.contains("--index-out=3="),
              "70. Выбор файлов передаётся по индексам")
        check(argsText.contains("--check-integrity=true")
                && argsText.contains("--seed-time=0"),
              "71. При продолжении выполняется проверка данных")
        check(!argsText.contains("secret") && !argsText.contains("token:")
                && !argsText.contains("all-proxy"),
              "72. Секрет RPC не передаётся аргументами")

        let magnetArgs = TorrentMetadataService.arguments(
            magnet: "magnet:?xt=urn:btih:\(metadata.infoHash)",
            directory: "/tmp/meta",
            tcpPort: 7000,
            udpPort: 7001
        )
        let magnetText = magnetArgs.joined(separator: " ")
        check(magnetText.contains("--bt-metadata-only=true")
                && magnetText.contains("--bt-save-metadata=true")
                && magnetText.hasSuffix("magnet:?xt=urn:btih:\(metadata.infoHash)"),
              "73. Получение метаданных не скачивает полезную нагрузку")
        check(!magnetText.contains("all-proxy") && !magnetText.contains("rpc-secret"),
              "74. Metadata-процесс не использует RPC-секрет и HTTP-прокси")
    }

    // MARK: - Session store

    private static func verifySessionStore(_ check: (Bool, String) -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify10-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TorrentSessionStore(root: root)
        let jobID = UUID()
        let data = Data("d4:infod4:name1:Te e".utf8)

        do {
            try store.saveSource(jobID, data: data)
            let source = store.sourceURL(jobID)
            let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            check(store.hasSource(jobID) && store.loadSource(jobID) == data,
                  "75. Source.torrent сохранён и прочитан")
            check(permissions & 0o077 == 0, "76. Source.torrent имеет права 0600")

            let runtime = try store.makeRuntimeDirectory(jobID)
            try Data("x".utf8).write(to: runtime.appendingPathComponent("aria2.conf"))
            TorrentSessionStore.cleanupStaleRuntimeDirectories(root: root)
            check(!FileManager.default.fileExists(atPath: runtime.path),
                  "77. Временный run-каталог очищен")
            check(store.hasSource(jobID),
                  "78. Очистка не удаляет данные незавершённой загрузки")
        } catch {
            check(false, "75. Session store: \(error)")
        }

        let tooLarge = Data(count: BencodeParser.maxBytes + 1)
        check(throwsTorrent { try store.saveSource(UUID(), data: tooLarge) },
              "79. Слишком большие метаданные не сохраняются")

        let controlURL = root.appendingPathComponent("control.aria2")
        var control = Data([0, 1, 0, 0, 0, 1, 0, 0, 0, 20])
        control += Data((0..<20).map { UInt8($0) })
        try? control.write(to: controlURL)
        let expected = (0..<20).map { String(format: "%02x", UInt8($0)) }.joined()
        check(TorrentControlFile.infoHash(at: controlURL) == expected,
              "79a. Control-файл aria2 прочитан")
        try? Data([0, 1]).write(to: controlURL)
        check(TorrentControlFile.infoHash(at: controlURL) == nil,
              "79b. Повреждённый control-файл отклонён")
    }

    // MARK: - Queue

    @MainActor
    private static func verifyQueue(_ check: @MainActor (Bool, String) -> Void) async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify10-queue-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DownloadHistoryStore(fileURL: directory.appendingPathComponent("history.json"))
        let normalEngine = BlockingEngine(kind: .aria2)
        let torrentEngine = BlockingTorrentEngine()
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: history,
            aria2Engine: normalEngine,
            torrentEngine: torrentEngine,
            torrentStore: TorrentSessionStore(root: directory.appendingPathComponent("sessions")),
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
        )

        let normal = DownloadRequest(
            accountID: "http",
            remoteName: "",
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: "https://example.com/normal.bin",
            name: "normal.bin",
            isDirectory: false,
            expectedSize: 100,
            destinationURL: directory.appendingPathComponent("normal.bin"),
            allowOverwrite: true
        )
        let torrent = DownloadRequest(
            accountID: "torrent",
            remoteName: "",
            providerID: .torrent,
            engineID: .torrent,
            resourceType: .torrent,
            sourcePath: "torrent:aa",
            name: "t1",
            isDirectory: true,
            expectedSize: 100,
            destinationURL: directory.appendingPathComponent("t1", isDirectory: true),
            allowOverwrite: true
        )
        let torrent2 = DownloadRequest(
            accountID: "torrent",
            remoteName: "",
            providerID: .torrent,
            engineID: .torrent,
            resourceType: .torrent,
            sourcePath: "torrent:bb",
            name: "t2",
            isDirectory: true,
            expectedSize: 100,
            destinationURL: directory.appendingPathComponent("t2", isDirectory: true),
            allowOverwrite: true
        )

        let ids = manager.enqueue([normal, torrent])
        check(ids.count == 2, "80. Два задания добавлены")
        check(await waitUntil { manager.activeJobs.count == 2 },
              "81. Обычная и торрент-загрузка идут параллельно")
        check(manager.isSleepPrevented,
              "82. Предотвращение сна включено при активных заданиях")

        let second = manager.enqueue([torrent2]).first!
        check(await waitUntil { manager.jobs.first(where: { $0.id == second })?.status == .queued },
              "83. Второй торрент ждёт свободный торрент-слот")

        let firstTorrentID = ids[1]
        await manager.pause(jobID: firstTorrentID)
        check(manager.jobs.first(where: { $0.id == firstTorrentID })?.status == .paused,
              "84. Торрент приостановлен")
        check(await waitUntil { manager.jobs.first(where: { $0.id == second })?.status.isActive == true },
              "85. Пауза освободила торрент-слот")
        check(manager.activeJobs.count == 2,
              "86. Обычная загрузка не заблокирована торрентом")

        manager.resume(jobID: firstTorrentID)
        check(manager.jobs.first(where: { $0.id == firstTorrentID })?.status == .queued,
              "87. Продолжение возвращает задание в очередь")
        torrentEngine.release(second)
        check(await waitUntil { manager.jobs.first(where: { $0.id == second })?.status == .completed },
              "88. Второй торрент завершён")
        check(await waitUntil { manager.jobs.first(where: { $0.id == firstTorrentID })?.status.isActive == true },
              "89. Приостановленный торрент продолжился после освобождения слота")

        await manager.cancel(jobID: firstTorrentID)
        check(manager.jobs.first(where: { $0.id == firstTorrentID })?.status == .cancelled,
              "90. Отмена освобождает торрент-слот")
        torrentEngine.release(ids[0])
        normalEngine.release(ids[0])
        _ = await waitUntil { manager.activeJobs.isEmpty }
        check(!manager.isSleepPrevented, "91. Предотвращение сна выключено")
    }

    @MainActor
    private static func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @MainActor
    private final class BlockingEngine: DownloadEngine {
        let kind: DownloadEngineKind
        private var released: Set<UUID> = []
        private var started: Set<UUID> = []

        init(kind: DownloadEngineKind) {
            self.kind = kind
        }

        func release(_ id: UUID) {
            released.insert(id)
        }

        func download(
            job: DownloadJob,
            progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
        ) async throws {
            started.insert(job.id)
            while !released.contains(job.id) {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            progress(DownloadEngineProgress(
                bytes: job.expectedSize ?? 0,
                totalBytes: job.expectedSize,
                speed: nil
            ))
        }
    }

    @MainActor
    private final class BlockingTorrentEngine: PausableDownloadEngine {
        let kind: DownloadEngineKind = .torrent
        private var released: Set<UUID> = []
        private var paused: Set<UUID> = []
        private var finished: Set<UUID> = []

        func release(_ id: UUID) {
            released.insert(id)
        }

        func pause(jobID: UUID) async {
            paused.insert(jobID)
        }

        func download(
            job: DownloadJob,
            progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
        ) async throws {
            if finished.contains(job.id) {
                paused.remove(job.id)
                finished.remove(job.id)
            }
            do {
                while !released.contains(job.id) {
                    if paused.contains(job.id) {
                        throw TorrentEngineError.pausedByUser
                    }
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
            } catch {
                finished.insert(job.id)
                throw error
            }
            finished.insert(job.id)
            progress(DownloadEngineProgress(
                bytes: job.expectedSize ?? 0,
                totalBytes: job.expectedSize,
                speed: nil,
                stage: .verifying,
                peerCount: 0,
                seederCount: 0
            ))
        }
    }
}
