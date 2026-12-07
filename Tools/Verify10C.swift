import Darwin
import Foundation

/// verify-10c: Комплексная проверка всех 5 задач Stage 10 BitTorrent:
/// - B-10-1: Настройки раздачи (seeding), лимиты ratio/time и жизненный цикл `.seeding`
/// - B-10-2: Сетевая изоляция P2P, IPv6-mapped SSRF, DNS rebinding, шифрование и прокси-конфиг
/// - B-10-3: Повторное добавление торрента с существующей сессией или внешним `.aria2` control-файлом
/// - B-10-4: DHT over IPv6, ручные порты, дополнительные трекеры и web seeds (0600 overrides, инвариантность infoHash)
/// - B-10-5: Очистка приватного кеша метаданных `torrents/<jobID>/` с защитой активных/DHT/симлинков
@main
struct Verify10C {
    @MainActor
    static func main() async {
        var passed = 0
        var failed = 0

        let check: (Bool, String) -> Void = { condition, label in
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if condition {
                passed += 1
            } else {
                failed += 1
            }
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-verify-10c-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        } catch {
            print("FAIL: не удалось создать временный каталог: \(error)")
            exit(1)
        }
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        section("B-10-1: Seeding & Seed Ratio Settings + Lifecycle")
        await verifyB101(tempRoot: tempRoot, check: check)

        section("B-10-2: P2P Network Isolation, IPv6-Mapped SSRF, DNS Rebinding, Encryption & Proxy")
        await verifyB102(check: check)

        section("B-10-3: Re-adding Torrent with Existing Session / Control File")
        await verifyB103(tempRoot: tempRoot, check: check)

        section("B-10-4: DHT over IPv6, Manual Ports & Extra Trackers / Web Seeds")
        await verifyB104(tempRoot: tempRoot, check: check)

        section("B-10-5: Private Torrent Metadata Cache Cleanup & Protection")
        await verifyB105(tempRoot: tempRoot, check: check)

        section("B-10-6: Download Integrity, Crash/Reboot Resume & Graceful Termination")
        await verifyB106(tempRoot: tempRoot, check: check)

        print("----------------------------------------------------------------")
        print("ИТОГО verify-10c: PASS=\(passed), FAIL=\(failed)")
        if failed == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 10.3 (B-10-1..B-10-6) ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failed)")
            exit(1)
        }
    }

    private static func section(_ title: String) {
        print("================================================================")
        print("— \(title)")
        print("================================================================")
    }

    // MARK: - Helpers & Fixtures

    @MainActor
    private static func waitUntil(
        timeout: TimeInterval = 5,
        pollNanos: UInt64 = 15_000_000,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollNanos)
        }
        return condition()
    }

    private struct TorrentFixture: Sendable {
        let data: Data
        let infoHash: String
        let metadata: TorrentMetadata
        let plan: TorrentOutputPlan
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
        for key in values.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            output += bstr(key) + values[key]!
        }
        return output + Data("e".utf8)
    }

    private static func makeTorrentFixture(
        name: String,
        files: [(path: [String], data: Data)],
        pieceLength: Int = 16384,
        isPrivate: Bool = false,
        announce: String? = "https://tracker.example.org/announce",
        announceList: [[String]]? = nil,
        urlList: [String]? = nil,
        singleURLListString: String? = nil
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
        if isPrivate {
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
        if let announceList {
            root["announce-list"] = blist(announceList.map { tier in
                blist(tier.map(bstr))
            })
        }
        if let singleURLListString {
            root["url-list"] = bstr(singleURLListString)
        } else if let urlList {
            root["url-list"] = blist(urlList.map(bstr))
        }
        let data = bdict(root)
        let infoHash = InsecureSHA1.hexDigest(infoBytes)
        let metadata = try! TorrentMetadataParser.parse(
            data: data,
            sourceKind: .torrentFile,
            policy: .production
        )
        let rawFiles = metadata.files.map { (components: $0.pathComponents, length: $0.length) }
        let made = try! TorrentPathPolicy.makePlan(
            torrentName: metadata.name,
            controlName: metadata.controlName,
            rawFiles: rawFiles,
            isMultiFile: metadata.isMultiFile
        )
        return TorrentFixture(
            data: data,
            infoHash: infoHash,
            metadata: metadata,
            plan: made.plan
        )
    }

    private static func makeControlFileData(infoHashHex: String) -> Data {
        var bytes: [UInt8] = [0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x14]
        var idx = infoHashHex.startIndex
        while idx < infoHashHex.endIndex {
            let next = infoHashHex.index(idx, offsetBy: 2)
            let byte = UInt8(infoHashHex[idx..<next], radix: 16) ?? 0
            bytes.append(byte)
            idx = next
        }
        // Trailing bytes to emulate real aria2 control file body
        bytes.append(contentsOf: [0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x01])
        return Data(bytes)
    }

    private static func makeTorrentRequest(
        fixture: TorrentFixture,
        destinationDirectory: URL,
        allowOverwrite: Bool = false,
        metadata: [String: String] = [:],
        includeData: Bool = true,
        networkOverrides: TorrentNetworkOverrides? = nil
    ) -> DownloadRequest {
        let info = TorrentJobInfo(
            metadata: fixture.metadata,
            selectedIndices: fixture.metadata.files.map(\.index),
            output: fixture.plan
        )
        let destination = destinationDirectory.appendingPathComponent(
            fixture.plan.rootName,
            isDirectory: fixture.plan.isDirectory
        )
        var safeMeta = metadata
        safeMeta["infoHash"] = fixture.infoHash
        return DownloadRequest(
            accountID: "torrent",
            remoteName: "",
            publicKey: nil,
            providerID: .torrent,
            engineID: .torrent,
            resourceType: .torrent,
            sourcePath: "torrent:\(fixture.infoHash)",
            name: fixture.plan.rootName,
            isDirectory: fixture.plan.isDirectory,
            expectedSize: info.selectedSize,
            destinationURL: destination,
            allowOverwrite: allowOverwrite,
            metadata: safeMeta,
            torrent: info,
            torrentData: includeData ? fixture.data : nil,
            torrentNetworkOverrides: networkOverrides
        )
    }

    private static func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.denbych.DownDone.verify10c.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func posixPermissions(at url: URL) -> Int? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return Int(st.st_mode & 0o777)
    }

    private static func setModificationDate(_ date: Date, at url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - B-10-1

    @MainActor
    private static func verifyB101(
        tempRoot: URL,
        check: (Bool, String) -> Void
    ) async {
        // 1. Defaults & clamping
        let defaultSettings = TorrentSettings()
        check(
            defaultSettings.seedAfterDownload == false
                && defaultSettings.seedRatioLimit == 1.0
                && defaultSettings.seedTimeMinutes == 0,
            "B-10-1.1: TorrentSettings defaults (seedAfterDownload=false, seedRatioLimit=1.0, seedTimeMinutes=0)"
        )

        let clampedNeg = TorrentSettings(seedRatioLimit: -1.0, seedTimeMinutes: -1)
        check(
            clampedNeg.seedRatioLimit == 0.0 && clampedNeg.seedTimeMinutes == 0,
            "B-10-1.2: Negative ratio/time clamped to 0"
        )

        let clampedHigh = TorrentSettings(seedRatioLimit: 999.0, seedTimeMinutes: 99_999)
        check(
            clampedHigh.seedRatioLimit == 100.0 && clampedHigh.seedTimeMinutes == 10_080,
            "B-10-1.3: Excessive ratio/time clamped to 100.0 / 10_080"
        )

        check(
            TorrentSettings.clampSeedRatio(.nan) == TorrentSettings.defaultSeedRatioLimit,
            "B-10-1.4: NaN seed ratio falls back to default 1.0"
        )

        // 2. UserDefaults save/load round-trip (unset default 1.0 vs explicit 0.0 unlimited)
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let loadedUnset = TorrentSettings.load(defaults: defaults)
        check(
            loadedUnset.seedAfterDownload == false
                && loadedUnset.seedRatioLimit == 1.0
                && loadedUnset.seedTimeMinutes == 0,
            "B-10-1.5: Unset UserDefaults loads default seedRatioLimit=1.0, seedAfterDownload=false, seedTimeMinutes=0"
        )

        let unlimitedSettings = TorrentSettings(
            seedAfterDownload: true,
            seedRatioLimit: 0.0,
            seedTimeMinutes: 120
        )
        unlimitedSettings.save(defaults: defaults)
        let loadedUnlimited = TorrentSettings.load(defaults: defaults)
        check(
            loadedUnlimited.seedAfterDownload == true
                && loadedUnlimited.seedRatioLimit == 0.0
                && loadedUnlimited.seedTimeMinutes == 120,
            "B-10-1.6: UserDefaults round-trip preserves explicit 0.0 unlimited seedRatioLimit (not reset to 1.0)"
        )

        let customSettings = TorrentSettings(
            seedAfterDownload: true,
            seedRatioLimit: 2.5,
            seedTimeMinutes: 45
        )
        customSettings.save(defaults: defaults)
        let loadedCustom = TorrentSettings.load(defaults: defaults)
        check(
            loadedCustom == customSettings,
            "B-10-1.7: UserDefaults round-trip preserves custom seeding ratio and time"
        )

        // 3. seedingConfigurationLines & seedingCLIArguments across all 5 modes
        let mode1 = TorrentSettings(seedAfterDownload: false, seedRatioLimit: 1.5, seedTimeMinutes: 60)
        let lines1 = TorrentDownloadEngine.seedingConfigurationLines(for: mode1)
        let cli1 = TorrentDownloadEngine.seedingCLIArguments(for: mode1)
        check(
            lines1 == ["seed-time=0", "seed-ratio=0"]
                && cli1 == ["--seed-time=0", "--seed-ratio=0"],
            "B-10-1.8: Mode 1 (seedAfterDownload=false) emits seed-time=0 and seed-ratio=0"
        )

        let mode2 = TorrentSettings(seedAfterDownload: true, seedRatioLimit: 1.5, seedTimeMinutes: 0)
        let lines2 = TorrentDownloadEngine.seedingConfigurationLines(for: mode2)
        let cli2 = TorrentDownloadEngine.seedingCLIArguments(for: mode2)
        check(
            lines2 == ["seed-ratio=1.50"]
                && !lines2.contains("seed-time=0")
                && !lines2.contains(where: { $0.hasPrefix("seed-time=") })
                && cli2 == ["--seed-ratio=1.50"],
            "B-10-1.9: Mode 2 (seed=true, ratio=1.5, time=0) emits seed-ratio=1.50 and NO seed-time=0"
        )

        let mode3 = TorrentSettings(seedAfterDownload: true, seedRatioLimit: 1.5, seedTimeMinutes: 60)
        let lines3 = TorrentDownloadEngine.seedingConfigurationLines(for: mode3)
        let cli3 = TorrentDownloadEngine.seedingCLIArguments(for: mode3)
        check(
            lines3 == ["seed-ratio=1.50", "seed-time=60"]
                && cli3 == ["--seed-ratio=1.50", "--seed-time=60"],
            "B-10-1.10: Mode 3 (seed=true, ratio=1.5, time=60) emits seed-ratio=1.50 and seed-time=60"
        )

        let mode4 = TorrentSettings(seedAfterDownload: true, seedRatioLimit: 0.0, seedTimeMinutes: 120)
        let lines4 = TorrentDownloadEngine.seedingConfigurationLines(for: mode4)
        let cli4 = TorrentDownloadEngine.seedingCLIArguments(for: mode4)
        check(
            lines4 == ["seed-ratio=0.0", "seed-time=120"]
                && cli4 == ["--seed-ratio=0.0", "--seed-time=120"],
            "B-10-1.11: Mode 4 (seed=true, ratio=0.0, time=120) emits seed-ratio=0.0 and seed-time=120"
        )

        let mode5 = TorrentSettings(seedAfterDownload: true, seedRatioLimit: 0.0, seedTimeMinutes: 0)
        let lines5 = TorrentDownloadEngine.seedingConfigurationLines(for: mode5)
        let cli5 = TorrentDownloadEngine.seedingCLIArguments(for: mode5)
        check(
            lines5 == ["seed-ratio=0.0"]
                && !lines5.contains("seed-time=0")
                && !lines5.contains(where: { $0.hasPrefix("seed-time=") })
                && cli5 == ["--seed-ratio=0.0"],
            "B-10-1.12: Mode 5 (seed=true, ratio=0.0, time=0) emits seed-ratio=0.0 and NO seed-time=0"
        )

        // Verify arguments() embeds seeding CLI arguments cleanly
        let fixture = makeTorrentFixture(
            name: "SeedFixture.bin",
            files: [([], Data(repeating: 0x5A, count: 4096))]
        )
        let cliArgs = TorrentDownloadEngine.arguments(
            configurationPath: "/tmp/aria2.conf",
            torrentPath: "/tmp/source.torrent",
            destinationDirectory: tempRoot,
            gid: "0123456789abcdef",
            selection: [1],
            plan: fixture.plan,
            isResume: false,
            settings: mode2
        )
        check(
            cliArgs.contains("--seed-ratio=1.50") && !cliArgs.contains("--seed-time=0"),
            "B-10-1.13: TorrentDownloadEngine.arguments uses seedingCLIArguments for mode 2"
        )

        // 4. DownloadManager + mock SeedingStoppableEngine lifecycle
        let b101Dir = tempRoot.appendingPathComponent("b101", isDirectory: true)
        let destDir = b101Dir.appendingPathComponent("dest", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let mockEngine = MockSeedingTorrentEngine()
        let store = TorrentSessionStore(root: b101Dir.appendingPathComponent("torrents", isDirectory: true))
        let history = DownloadHistoryStore(fileURL: b101Dir.appendingPathComponent("history.json"))
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: history,
            torrentEngine: mockEngine,
            torrentStore: store,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )

        let req = makeTorrentRequest(fixture: fixture, destinationDirectory: destDir)
        let ids = manager.enqueue([req])
        guard let jobID = ids.first else {
            check(false, "B-10-1.14: Enqueue seeding torrent job")
            return
        }

        let started = await waitUntil { mockEngine.activeJobID == jobID }
        let preparingJob = manager.jobs.first { $0.id == jobID }
        check(
            started && preparingJob?.status == .preparing,
            "B-10-1.14: Job enters .preparing before first progress snapshot"
        )

        // Transition .preparing -> .downloading
        mockEngine.emit(
            jobID: jobID,
            progress: DownloadEngineProgress(
                bytes: 2048,
                totalBytes: 4096,
                speed: 102_400,
                eta: 1,
                stage: .downloading,
                uploadSpeed: 8192,
                peerCount: 5,
                seederCount: 2
            )
        )
        let downloadingJob = manager.jobs.first { $0.id == jobID }
        check(
            downloadingJob?.status == .downloading
                && downloadingJob?.stage == .downloading
                && downloadingJob.map { manager.canPause($0) } == true
                && downloadingJob.map { manager.canStopSeeding($0) } == false,
            "B-10-1.15: During .downloading: canPause==true, canStopSeeding==false"
        )

        // Transition .downloading -> .seeding with uploadedBytes & seedRatio
        mockEngine.emit(
            jobID: jobID,
            progress: DownloadEngineProgress(
                bytes: 4096,
                totalBytes: 4096,
                speed: 0,
                eta: nil,
                stage: .seeding,
                uploadSpeed: 65_536,
                peerCount: 4,
                seederCount: 1,
                uploadedBytes: 6144,
                seedRatio: 1.5
            )
        )
        let seedingJob = manager.jobs.first { $0.id == jobID }
        check(
            seedingJob?.status == .downloading
                && seedingJob?.stage == .seeding
                && seedingJob?.uploadedBytes == 6144
                && seedingJob?.seedRatio == 1.5
                && seedingJob?.uploadSpeed == 65_536,
            "B-10-1.16: Job enters .seeding with live uploadedBytes (6144) and seedRatio (1.5)"
        )

        check(
            seedingJob.map { manager.canPause($0) } == false
                && seedingJob.map { manager.canStopSeeding($0) } == true,
            "B-10-1.17: During .seeding: canPause==false, canStopSeeding==true"
        )

        // Attempting pause during seeding must be a no-op
        await manager.pause(jobID: jobID)
        let afterIgnoredPause = manager.jobs.first { $0.id == jobID }
        check(
            mockEngine.pausedJobIDs.isEmpty
                && afterIgnoredPause?.status == .downloading
                && afterIgnoredPause?.stage == .seeding,
            "B-10-1.18: Calling pause() during .seeding is ignored and keeps job seeding"
        )

        // Stop seeding -> invokes engine.stopSeeding, finishes as .completed, clears live stats
        manager.stopSeeding(jobID: jobID)
        let finished = await waitUntil {
            manager.jobs.first(where: { $0.id == jobID })?.status.isTerminal == true
        }
        let completedJob = manager.jobs.first { $0.id == jobID }
        check(
            finished && mockEngine.stoppedSeedingJobIDs.contains(jobID),
            "B-10-1.19: stopSeeding(jobID:) invokes engine.stopSeeding(jobID:)"
        )
        check(
            completedJob?.status == .completed && completedJob?.errorMessage == nil,
            "B-10-1.20: After stopSeeding, job finishes as .completed (NOT .cancelled or .paused)"
        )
        check(
            completedJob?.uploadedBytes == nil
                && completedJob?.seedRatio == nil
                && completedJob?.uploadSpeed == nil
                && completedJob?.peerCount == nil
                && completedJob?.seederCount == nil
                && completedJob?.stage == nil,
            "B-10-1.21: Live uploadedBytes/seedRatio/uploadSpeed/peers/stage cleared on completion"
        )
    }

    // MARK: - B-10-2

    @MainActor
    private static func verifyB102(check: (Bool, String) -> Void) async {
        // 1. Blocked IP literals & special/metadata hosts
        let forbiddenIPs = [
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "::ffff:169.254.169.254",
            "64:ff9b::127.0.0.1",
            "192.0.2.1",
            "198.51.100.1",
            "203.0.113.1",
            "100.64.0.1",
            "127.1",
            "2130706433",
            "[fe80::1%en0]"
        ]
        var allForbiddenBlockedByHTTP = true
        var allForbiddenBlockedByTorrent = true
        for candidate in forbiddenIPs {
            if !HTTPURLPolicy.isForbiddenIPAddress(candidate) {
                allForbiddenBlockedByHTTP = false
                print("  detail: HTTPURLPolicy.isForbiddenIPAddress did NOT block \(candidate)")
            }
            if !TorrentNetworkPolicy.isLocalOrServiceHost(candidate) {
                allForbiddenBlockedByTorrent = false
                print("  detail: TorrentNetworkPolicy.isLocalOrServiceHost did NOT block \(candidate)")
            }
        }
        check(
            allForbiddenBlockedByHTTP,
            "B-10-2.1: HTTPURLPolicy.isForbiddenIPAddress blocks IPv6-mapped, NAT64, doc/CGNAT, legacy IPv4 & link-local zone IPs"
        )
        check(
            allForbiddenBlockedByTorrent,
            "B-10-2.2: TorrentNetworkPolicy.isLocalOrServiceHost blocks IPv6-mapped, NAT64, doc/CGNAT, legacy IPv4 & link-local zone IPs"
        )

        let forbiddenHosts = [
            "metadata.google.internal",
            "host.docker.internal"
        ]
        let allHostsBlocked = forbiddenHosts.allSatisfy { host in
            TorrentNetworkPolicy.isLocalOrServiceHost(host)
                && ((try? HTTPURLPolicy.validateHostSyntax(host)) == nil)
        }
        check(
            allHostsBlocked,
            "B-10-2.3: Blocks metadata.google.internal and host.docker.internal in both HTTPURLPolicy and TorrentNetworkPolicy"
        )

        // 2. Allowed public IPs & benign retracker.local
        let publicIPs = ["1.1.1.1", "93.184.216.34", "2606:2800:220:1::1"]
        let allPublicAllowed = publicIPs.allSatisfy { ip in
            !HTTPURLPolicy.isForbiddenIPAddress(ip)
                && !TorrentNetworkPolicy.isForbiddenIPAddress(ip)
                && !TorrentNetworkPolicy.isLocalOrServiceHost(ip)
        }
        check(
            allPublicAllowed,
            "B-10-2.4: Allows public IPv4/IPv6 addresses (1.1.1.1, 93.184.216.34, 2606:2800:220:1::1)"
        )

        check(
            TorrentNetworkPolicy.isBenignRetrackerURL("http://retracker.local/announce")
                && TorrentNetworkPolicy.isBenignRetrackerURL("http://sub.retracker.local/announce")
                && !TorrentNetworkPolicy.isBenignRetrackerURL("http://metadata.local/announce"),
            "B-10-2.5: isBenignRetrackerURL allows retracker.local / *.retracker.local and rejects other .local hosts"
        )

        // 3. DNS rebinding / private-address tracker & web seed pre-flight with injectable HostResolver
        let policy = TorrentNetworkPolicy.production
        let mixedTrackerURL = URL(string: "https://rebind.example.org/announce")!
        let mixedResult = await policy.validateTrackerWithDNS(mixedTrackerURL) { _ in
            ["93.184.216.34", "127.0.0.1"]
        }
        check(
            mixedResult == .blockedPrivateAddress("127.0.0.1"),
            "B-10-2.6: Tracker resolving to [93.184.216.34, 127.0.0.1] returns .blockedPrivateAddress(\"127.0.0.1\")"
        )

        let v6MappedTrackerURL = URL(string: "https://v6rebind.example.org/announce")!
        let v6MappedResult = await policy.validateTrackerWithDNS(v6MappedTrackerURL) { _ in
            ["::ffff:10.0.0.5"]
        }
        check(
            v6MappedResult == .blockedPrivateAddress("::ffff:10.0.0.5"),
            "B-10-2.7: Tracker resolving to [::ffff:10.0.0.5] returns .blockedPrivateAddress"
        )

        let metadataSeedURL = URL(string: "https://seed-rebind.example.org/file.bin")!
        let metadataSeedResult = await policy.validateWebSeedWithDNS(metadataSeedURL) { _ in
            ["169.254.169.254"]
        }
        check(
            metadataSeedResult == .blockedPrivateAddress("169.254.169.254"),
            "B-10-2.8: Web seed resolving to [169.254.169.254] returns .blockedPrivateAddress"
        )

        let publicTrackerResult = await policy.validateTrackerWithDNS(
            URL(string: "https://tracker.example.org/announce")!
        ) { _ in
            ["93.184.216.34"]
        }
        let publicSeedResult = await policy.validateWebSeedWithDNS(
            URL(string: "https://mirror.example.org/files/")!
        ) { _ in
            ["93.184.216.34"]
        }
        check(
            publicTrackerResult == .allowed && publicSeedResult == .allowed,
            "B-10-2.9: Public tracker and web seed resolving to [93.184.216.34] return .allowed"
        )

        // 4. TorrentDownloadEngine.validateNetworkURLsWithDNS
        var trackerRejectedAddress: String?
        do {
            try await TorrentDownloadEngine.validateNetworkURLsWithDNS(
                trackers: ["https://evil-tracker.example.org/announce"],
                webSeeds: [],
                policy: .production,
                resolver: { _ in ["93.184.216.34", "127.0.0.1"] }
            )
        } catch TorrentEngineError.unsafeNetworkAddress(let addr) {
            trackerRejectedAddress = addr
        } catch {
            trackerRejectedAddress = nil
        }
        check(
            trackerRejectedAddress == "127.0.0.1",
            "B-10-2.10: validateNetworkURLsWithDNS rejects private-resolving tracker with .unsafeNetworkAddress"
        )

        var seedRejectedAddress: String?
        do {
            try await TorrentDownloadEngine.validateNetworkURLsWithDNS(
                trackers: ["https://ok-tracker.example.org/announce"],
                webSeeds: ["https://evil-seed.example.org/data/"],
                policy: .production,
                resolver: { host in
                    host == "evil-seed.example.org" ? ["169.254.169.254"] : ["93.184.216.34"]
                }
            )
        } catch TorrentEngineError.unsafeNetworkAddress(let addr) {
            seedRejectedAddress = addr
        } catch {
            seedRejectedAddress = nil
        }
        check(
            seedRejectedAddress == "169.254.169.254",
            "B-10-2.11: validateNetworkURLsWithDNS rejects private-resolving web seed with .unsafeNetworkAddress"
        )

        var publicPassed = false
        do {
            try await TorrentDownloadEngine.validateNetworkURLsWithDNS(
                trackers: ["https://ok-tracker.example.org/announce", "udp://udp-tracker.example.org:6969"],
                webSeeds: ["https://ok-seed.example.org/data/"],
                policy: .production,
                resolver: { _ in ["93.184.216.34", "2606:2800:220:1::1"] }
            )
            publicPassed = true
        } catch {
            publicPassed = false
        }
        check(
            publicPassed,
            "B-10-2.12: validateNetworkURLsWithDNS passes public trackers and web seeds"
        )

        // 5. TorrentRuntimeConfiguration.configurationLines (proxy, crypto, disablePeerDiscovery)
        let endpoint = Aria2RPCEndpoint(port: 16801, secret: "unit-test-rpc-secret")
        let proxyURL = "http://yd-proxyuser:yd-proxypass@127.0.0.1:41234"
        let isolatedSettings = TorrentSettings(
            requirePeerEncryption: true,
            disablePeerDiscovery: true,
            enableDHT6: true
        )
        let lines = TorrentRuntimeConfiguration.configurationLines(
            endpoint: endpoint,
            sessionPath: "/tmp/aria2.session",
            listenPort: 51413,
            dhtPort: 51414,
            isPrivate: false,
            settings: isolatedSettings,
            dhtFilePath: "/tmp/dht.dat",
            dht6FilePath: "/tmp/dht6.dat",
            proxyURL: proxyURL
        )
        check(
            lines.contains("http-proxy=\(proxyURL)")
                && lines.contains("https-proxy=\(proxyURL)")
                && lines.contains("no-proxy=")
                && !lines.contains(where: { $0.hasPrefix("all-proxy=") }),
            "B-10-2.13: configurationLines with proxyURL emits http-proxy=, https-proxy=, no-proxy= and NEVER all-proxy="
        )
        check(
            lines.contains("bt-require-crypto=true")
                && lines.contains("bt-min-crypto-level=arc4")
                && lines.contains("peer-id-prefix=")
                && lines.contains("peer-agent=BitTorrent")
                && lines.contains("user-agent=BitTorrent"),
            "B-10-2.14: torrent configuration requires ARC4 and masks the client fingerprint"
        )
        check(
            lines.contains("enable-dht=false")
                && lines.contains("enable-dht6=false")
                && lines.contains("enable-peer-exchange=false")
                && lines.contains("bt-enable-lpd=false")
                && !lines.contains(where: { $0.hasPrefix("dht-entry-point=") })
                && !lines.contains(where: { $0.hasPrefix("dht-entry-point6=") }),
            "B-10-2.15: disablePeerDiscovery=true on public torrent disables DHT, DHT6, PEX, LPD and omits DHT entry points"
        )

        // 6. TorrentMetadataService.arguments with confPath
        let magnetURI = "magnet:?xt=urn%3Abtih%3A0123456789abcdef0123456789abcdef01234567"
        let confPath = "/tmp/dd-meta/aria2-meta.conf"
        let metaArgs = TorrentMetadataService.arguments(
            magnet: magnetURI,
            directory: "/tmp/dd-meta",
            tcpPort: 51413,
            udpPort: 51414,
            confPath: confPath,
            enableDHT: false,
            enableDHT6: false,
            enablePEX: false,
            privacy: isolatedSettings.privacyModes
        )
        let joinedMetaArgs = metaArgs.joined(separator: " ")
        check(
            metaArgs.contains("--conf-path=\(confPath)")
                && metaArgs.last == magnetURI,
            "B-10-2.16: TorrentMetadataService.arguments passes --conf-path= and keeps magnet as last arg"
        )
        check(
            !joinedMetaArgs.contains("http-proxy")
                && !joinedMetaArgs.contains("https-proxy")
                && !joinedMetaArgs.contains("all-proxy")
                && !joinedMetaArgs.contains("yd-proxypass")
                && metaArgs.contains("--bt-require-crypto=true")
                && metaArgs.contains("--bt-min-crypto-level=arc4")
                && metaArgs.contains("--peer-id-prefix=")
                && metaArgs.contains("--peer-agent=BitTorrent")
                && metaArgs.contains("--user-agent=BitTorrent"),
            "B-10-2.17: magnet lookup uses both privacy modes and keeps proxy credentials off the CLI"
        )
        let shareLines = TorrentShareSessionManager.configurationLines(
            endpoint: endpoint,
            listenPort: 51413,
            dhtPort: 51414,
            dhtFilePath: nil,
            autoStopAfterOneCopy: true,
            privacy: isolatedSettings.privacyModes
        )
        check(
            isolatedSettings.privacyModes.aria2Options.allSatisfy(shareLines.contains),
            "B-10-2.18: shared torrents apply the same privacy flags"
        )
        check(
            TorrentSettings(requirePeerEncryption: false).privacyModes.aria2Options
                == ["peer-id-prefix=", "peer-agent=BitTorrent", "user-agent=BitTorrent"]
                && TorrentSettings(anonymousMode: false).privacyModes.aria2Options
                    == ["bt-require-crypto=true", "bt-min-crypto-level=arc4"],
            "B-10-2.19: both privacy modes can be disabled independently"
        )
    }

    // MARK: - B-10-3

    @MainActor
    private static func verifyB103(
        tempRoot: URL,
        check: (Bool, String) -> Void
    ) async {
        let b103Dir = tempRoot.appendingPathComponent("b103", isDirectory: true)
        let folderA = b103Dir.appendingPathComponent("folder-a", isDirectory: true)
        let folderB = b103Dir.appendingPathComponent("folder-b", isDirectory: true)
        let folderExt = b103Dir.appendingPathComponent("folder-ext", isDirectory: true)
        let folderConflict = b103Dir.appendingPathComponent("folder-conflict", isDirectory: true)
        for dir in [folderA, folderB, folderExt, folderConflict] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let fixture = makeTorrentFixture(
            name: "SessionFixture.iso",
            files: [([], Data(repeating: 0x33, count: 4096))]
        )
        let otherFixture = makeTorrentFixture(
            name: "BlockerTorrent.bin",
            files: [([], Data(repeating: 0x44, count: 2048))]
        )

        let engine = MockControllableTorrentEngine()
        let store = TorrentSessionStore(root: b103Dir.appendingPathComponent("torrents", isDirectory: true))
        let historyURL = b103Dir.appendingPathComponent("history.json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            torrentEngine: engine,
            torrentStore: store,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )

        // 1. Paused job match + resumeOrRetryExistingTorrent -> queued with torrentResume == "true"
        let pausedJobID = manager.enqueue([makeTorrentRequest(fixture: fixture, destinationDirectory: folderA)]).first!
        let startedPaused = await waitUntil { engine.startedIDs.contains(pausedJobID) }
        if startedPaused {
            engine.emitDownloading(jobID: pausedJobID, bytes: 1024, total: 4096)
            await manager.pause(jobID: pausedJobID)
        }
        let pausedMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderA
        )
        if case .matchingJob(let matched) = pausedMatch {
            check(
                matched.id == pausedJobID && matched.status == .paused,
                "B-10-3.1: findExistingTorrentSession finds matching .paused job in same folder"
            )
        } else {
            check(false, "B-10-3.1: findExistingTorrentSession finds matching .paused job in same folder")
        }

        // Different destination folder -> nil (no false positive!)
        let otherDirMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderB
        )
        check(
            otherDirMatch == nil,
            "B-10-3.2: Different destination folder returns nil (no false positive)"
        )

        // Hold the single torrent slot with a blocker job so resuming leaves pausedJobID deterministically in .queued
        let blockerID = manager.enqueue([makeTorrentRequest(fixture: otherFixture, destinationDirectory: folderB)]).first!
        _ = await waitUntil { engine.startedIDs.contains(blockerID) }

        let resumedOK = manager.resumeOrRetryExistingTorrent(jobID: pausedJobID)
        let resumedJob = manager.jobs.first { $0.id == pausedJobID }
        check(
            resumedOK
                && resumedJob?.status == .queued
                && resumedJob?.metadata["torrentResume"] == "true",
            "B-10-3.3: resumeOrRetryExistingTorrent resumes paused job to .queued with torrentResume==\"true\""
        )

        // Release blocker and fail pausedJobID so we can test .failed match + active/queued preference
        engine.setBehavior(for: pausedJobID, .fail("Simulated tracker failure"))
        engine.finish(jobID: blockerID)
        let failedDone = await waitUntil {
            manager.jobs.first(where: { $0.id == pausedJobID })?.status == .failed
        }
        check(
            failedDone && store.hasSource(pausedJobID),
            "B-10-3.4: Failed torrent job preserves source.torrent for recovery"
        )

        let failedMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderA
        )
        if case .matchingJob(let matched) = failedMatch {
            check(
                matched.id == pausedJobID && matched.status == .failed,
                "B-10-3.5: findExistingTorrentSession finds matching .failed job with source.torrent"
            )
        } else {
            check(false, "B-10-3.5: findExistingTorrentSession finds matching .failed job with source.torrent")
        }

        // Retrying the failed job reuses the same UUID in place (no duplicate entry) and transitions it back to active/queued.
        let startsBeforeRetry = engine.startCounts[pausedJobID, default: 0]
        let retriedOK = manager.resumeOrRetryExistingTorrent(jobID: pausedJobID)
        let activeRetryStarted = await waitUntil {
            engine.startCounts[pausedJobID, default: 0] > startsBeforeRetry
                && engine.isHolding(pausedJobID)
        }
        let matchingJobsCount = manager.jobs.filter { $0.torrent?.metadata.infoHash == fixture.infoHash }.count
        let preferredMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderA
        )
        if case .matchingJob(let matched) = preferredMatch {
            check(
                retriedOK
                    && activeRetryStarted
                    && matched.id == pausedJobID
                    && matchingJobsCount == 1
                    && (matched.status.isActive || matched.status == .queued),
                "B-10-3.6: resumeOrRetryExistingTorrent retries .failed job in place without duplicate entry"
            )
        } else {
            check(false, "B-10-3.6: resumeOrRetryExistingTorrent retries .failed job in place without duplicate entry")
        }
        engine.finish(jobID: pausedJobID)
        _ = await waitUntil {
            manager.jobs.first(where: { $0.id == pausedJobID })?.status.isTerminal == true
        }

        // 2. Interrupted job loaded from persisted history + resumeOrRetryExistingTorrent
        let interruptedDir = b103Dir.appendingPathComponent("interrupted-case", isDirectory: true)
        let interruptedDest = interruptedDir.appendingPathComponent("dest", isDirectory: true)
        try? FileManager.default.createDirectory(at: interruptedDest, withIntermediateDirectories: true)
        let interruptedStore = TorrentSessionStore(root: interruptedDir.appendingPathComponent("torrents", isDirectory: true))
        let interruptedHistory = DownloadHistoryStore(fileURL: interruptedDir.appendingPathComponent("history.json"))
        let interruptedID = UUID()
        try? interruptedStore.saveSource(interruptedID, data: fixture.data)
        var interruptedJob = DownloadJob(
            id: interruptedID,
            accountID: "torrent",
            remoteName: "",
            providerID: .torrent,
            engineID: .torrent,
            resourceType: .torrent,
            sourcePath: "torrent:\(fixture.infoHash)",
            name: fixture.plan.rootName,
            isDirectory: fixture.plan.isDirectory,
            destinationURL: interruptedDest.appendingPathComponent(fixture.plan.rootName, isDirectory: fixture.plan.isDirectory),
            expectedSize: fixture.metadata.totalSize,
            allowOverwrite: false,
            metadata: ["infoHash": fixture.infoHash],
            torrent: TorrentJobInfo(
                metadata: fixture.metadata,
                selectedIndices: fixture.metadata.files.map(\.index),
                output: fixture.plan
            )
        )
        interruptedJob.status = .interrupted
        try? interruptedHistory.save([interruptedJob])

        let interruptedEngine = MockControllableTorrentEngine()
        let interruptedManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: interruptedHistory,
            torrentEngine: interruptedEngine,
            torrentStore: interruptedStore,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        let interruptedMatch = interruptedManager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: interruptedDest
        )
        let interruptedRetryOK = interruptedManager.resumeOrRetryExistingTorrent(jobID: interruptedID)
        let retriedInterruptedStarted = await waitUntil {
            interruptedEngine.isHolding(interruptedID)
        }
        let retriedInterruptedJob = interruptedManager.jobs.first { $0.id == interruptedID }
        if case .matchingJob(let matched) = interruptedMatch {
            check(
                matched.id == interruptedID
                    && matched.status == .interrupted
                    && interruptedRetryOK
                    && retriedInterruptedStarted
                    && interruptedManager.jobs.count == 1
                    && retriedInterruptedJob?.metadata["torrentResume"] == "true"
                    && interruptedStore.hasSource(interruptedID),
                "B-10-3.7: Matching .interrupted job with source.torrent detected and retried cleanly in place"
            )
        } else {
            check(false, "B-10-3.7: Matching .interrupted job with source.torrent detected and retried cleanly in place")
        }
        interruptedEngine.finish(jobID: interruptedID)
        _ = await waitUntil {
            interruptedManager.jobs.first(where: { $0.id == interruptedID })?.status.isTerminal == true
        }

        // 3. External matching .aria2 control file (no job in manager)
        let extControlURL = folderExt.appendingPathComponent("\(fixture.metadata.controlName).aria2", isDirectory: false)
        try? makeControlFileData(infoHashHex: fixture.infoHash).write(to: extControlURL)
        check(
            TorrentControlFile.infoHash(at: extControlURL) == fixture.infoHash,
            "B-10-3.8: Crafted .aria2 control file parses back exact 20-byte infoHash"
        )
        let extMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderExt
        )
        check(
            extMatch == .externalControlFile(extControlURL.standardizedFileURL),
            "B-10-3.9: External .aria2 file with matching infoHash and no job returns .externalControlFile(url)"
        )

        // 4. Conflicting .aria2 control file with different infoHash
        let differentHash = String(repeating: "ab", count: 20)
        let conflictControlURL = folderConflict.appendingPathComponent("\(fixture.metadata.controlName).aria2", isDirectory: false)
        try? makeControlFileData(infoHashHex: differentHash).write(to: conflictControlURL)
        let conflictMatch = manager.findExistingTorrentSession(
            infoHash: fixture.infoHash,
            controlName: fixture.metadata.controlName,
            destinationDirectory: folderConflict
        )
        check(
            conflictMatch == .conflictingControlFile(conflictControlURL.standardizedFileURL),
            "B-10-3.10: .aria2 file with different infoHash returns .conflictingControlFile(url)"
        )

        // 5. LinkDownloadViewModel external resume flow
        let torrentFileURL = b103Dir.appendingPathComponent("SessionFixture.torrent", isDirectory: false)
        try? fixture.data.write(to: torrentFileURL)
        // Put partial target file in folderExt alongside extControlURL to verify non-suffixed exact path!
        let partialTargetURL = folderExt.appendingPathComponent(fixture.metadata.name, isDirectory: false)
        try? Data(repeating: 0x00, count: 512).write(to: partialTargetURL)

        let vm = LinkDownloadViewModel(
            registry: ProviderRegistry(registerBuiltIns: false),
            cookieStore: NoopCookieStore(),
            torrentService: NoopTorrentMetadataFetcher(),
            torrentPolicy: .production
        )
        vm.destinationDirectory = folderExt
        vm.loadTorrentFile(torrentFileURL)
        vm.refreshExistingTorrentSession(using: manager)

        check(
            vm.existingTorrentSession == .externalControlFile(extControlURL.standardizedFileURL)
                && vm.confirmResumeExternalTorrentSession == false,
            "B-10-3.11: LinkDownloadViewModel detects .externalControlFile with confirmation initially false"
        )

        let unconfirmedReq = vm.buildDownloadRequests().first
        check(
            unconfirmedReq?.allowOverwrite == false
                && unconfirmedReq?.metadata["torrentResume"] == nil
                && unconfirmedReq?.destinationURL.standardizedFileURL != partialTargetURL.standardizedFileURL,
            "B-10-3.12: Without confirmation, buildDownloadRequests disambiguates path and sets allowOverwrite=false"
        )

        vm.confirmResumeExternalTorrentSession = true
        let confirmedReq = vm.buildDownloadRequests().first
        check(
            confirmedReq?.allowOverwrite == true
                && confirmedReq?.metadata["torrentResume"] == "true"
                && confirmedReq?.destinationURL.standardizedFileURL == partialTargetURL.standardizedFileURL,
            "B-10-3.13: With confirmResumeExternalTorrentSession=true, buildDownloadRequests produces allowOverwrite=true, torrentResume=\"true\" and exact non-suffixed destinationURL"
        )
    }

    // MARK: - B-10-4

    @MainActor
    private static func verifyB104(
        tempRoot: URL,
        check: (Bool, String) -> Void
    ) async {
        // 1. TorrentSettings.sanitizeManualPort & UserDefaults round-trip
        check(
            TorrentSettings.sanitizeManualPort(0) == nil
                && TorrentSettings.sanitizeManualPort(-1) == nil
                && TorrentSettings.sanitizeManualPort(80) == nil
                && TorrentSettings.sanitizeManualPort(1023) == nil
                && TorrentSettings.sanitizeManualPort(65536) == nil,
            "B-10-4.1: sanitizeManualPort rejects 0, -1, 80, 1023, 65536"
        )
        check(
            TorrentSettings.sanitizeManualPort(1024) == 1024
                && TorrentSettings.sanitizeManualPort(51413) == 51413
                && TorrentSettings.sanitizeManualPort(65535) == 65535,
            "B-10-4.2: sanitizeManualPort accepts 1024, 51413, 65535"
        )

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedPorts = TorrentSettings(
            enableDHT6: true,
            manualListenPort: 51413,
            manualDHTPort: 51414
        )
        savedPorts.save(defaults: defaults)
        let loadedPorts = TorrentSettings.load(defaults: defaults)
        check(
            loadedPorts.enableDHT6 == true
                && loadedPorts.manualListenPort == 51413
                && loadedPorts.manualDHTPort == 51414,
            "B-10-4.3: Manual ports and enableDHT6 round-trip through UserDefaults"
        )

        let clearedPorts = TorrentSettings(
            enableDHT6: false,
            manualListenPort: nil,
            manualDHTPort: nil
        )
        clearedPorts.save(defaults: defaults)
        let loadedCleared = TorrentSettings.load(defaults: defaults)
        check(
            loadedCleared.enableDHT6 == false
                && loadedCleared.manualListenPort == nil
                && loadedCleared.manualDHTPort == nil
                && defaults.object(forKey: TorrentSettings.manualListenPortKey) == nil
                && defaults.object(forKey: TorrentSettings.manualDHTPortKey) == nil,
            "B-10-4.4: Clearing manual ports to nil removes keys and loads back as nil"
        )

        // 2. TorrentPortAllocator
        check(
            TorrentPortAllocator.resolveTCP(preferred: 51413) == 51413
                && TorrentPortAllocator.resolveUDP(preferred: 51414) == 51414,
            "B-10-4.5: TorrentPortAllocator returns valid preferred ports (51413 TCP, 51414 UDP)"
        )
        let fallbackTCP = TorrentPortAllocator.resolveTCP(preferred: 80)
        check(
            (fallbackTCP ?? 0) >= 1024,
            "B-10-4.6: TorrentPortAllocator.resolveTCP(preferred: 80) falls back to ephemeral port >= 1024"
        )

        // 3. TorrentRuntimeConfiguration.configurationLines with enableDHT6
        let endpoint = Aria2RPCEndpoint(port: 16802, secret: "dht6-test-secret")
        let dht6Settings = TorrentSettings(enableDHT6: true)
        let publicLines = TorrentRuntimeConfiguration.configurationLines(
            endpoint: endpoint,
            sessionPath: "/tmp/s.session",
            listenPort: 51413,
            dhtPort: 51414,
            isPrivate: false,
            settings: dht6Settings,
            dhtFilePath: "/tmp/dht.dat",
            dht6FilePath: "/tmp/dht6.dat",
            extraTrackers: ["https://extra-tracker.example.org/announce", "udp://tracker.example.net:6969"]
        )
        check(
            publicLines.contains("enable-dht6=true")
                && publicLines.contains(where: { $0.hasPrefix("dht-entry-point6=") })
                && publicLines.contains("dht-file-path6=/tmp/dht6.dat")
                && publicLines.contains("bt-tracker=https://extra-tracker.example.org/announce,udp://tracker.example.net:6969"),
            "B-10-4.7: Public torrent with enableDHT6=true emits enable-dht6=true, dht-entry-point6=, dht-file-path6= and bt-tracker="
        )

        let privateLines = TorrentRuntimeConfiguration.configurationLines(
            endpoint: endpoint,
            sessionPath: "/tmp/s.session",
            listenPort: 51413,
            dhtPort: 51414,
            isPrivate: true,
            settings: dht6Settings,
            dhtFilePath: "/tmp/dht.dat",
            dht6FilePath: "/tmp/dht6.dat",
            extraTrackers: ["https://extra-tracker.example.org/announce"]
        )
        check(
            privateLines.contains("enable-dht6=false")
                && !privateLines.contains(where: { $0.hasPrefix("dht-entry-point6=") })
                && !privateLines.contains(where: { $0.hasPrefix("dht-file-path6=") })
                && !privateLines.contains(where: { $0.hasPrefix("bt-tracker=") }),
            "B-10-4.8: Private torrent forces enable-dht6=false and omits dht6/bt-tracker lines"
        )

        // 4. LinkDownloadViewModel extra trackers & web seeds
        let b104Dir = tempRoot.appendingPathComponent("b104", isDirectory: true)
        try? FileManager.default.createDirectory(at: b104Dir, withIntermediateDirectories: true)

        let publicFixture = makeTorrentFixture(
            name: "PublicRelease",
            files: [(["readme.txt"], Data("hello world".utf8))],
            isPrivate: false,
            urlList: ["https://existing-mirror.example.org/files/"]
        )
        let privateFixture = makeTorrentFixture(
            name: "PrivateRelease",
            files: [(["secret.txt"], Data("private payload".utf8))],
            isPrivate: true
        )
        let publicTorrentURL = b104Dir.appendingPathComponent("public.torrent")
        let privateTorrentURL = b104Dir.appendingPathComponent("private.torrent")
        try? publicFixture.data.write(to: publicTorrentURL)
        try? privateFixture.data.write(to: privateTorrentURL)

        let vm = LinkDownloadViewModel(
            registry: ProviderRegistry(registerBuiltIns: false),
            cookieStore: NoopCookieStore(),
            torrentService: NoopTorrentMetadataFetcher(),
            torrentPolicy: .production
        )
        vm.destinationDirectory = b104Dir
        vm.loadTorrentFile(publicTorrentURL)

        let addedHTTPTracker = vm.addExtraTracker("http://tracker1.example.org/announce", policy: .production)
        let addedHTTPSTracker = vm.addExtraTracker("https://tracker2.example.org/announce", policy: .production)
        let addedUDPTracker = vm.addExtraTracker("udp://tracker3.example.org:6969/announce", policy: .production)
        check(
            vm.canAddExtraTorrentSources
                && addedHTTPTracker && addedHTTPSTracker && addedUDPTracker
                && vm.extraTrackers.count == 3,
            "B-10-4.9: LinkDownloadViewModel accepts valid public http://, https://, udp://host:port trackers"
        )

        let addedHTTPSeed = vm.addExtraWebSeed("http://mirror1.example.org/files/", policy: .production)
        let addedHTTPSSeed = vm.addExtraWebSeed("https://mirror2.example.org/files/", policy: .production)
        check(
            addedHTTPSeed && addedHTTPSSeed && vm.extraWebSeeds.count == 2,
            "B-10-4.10: LinkDownloadViewModel accepts valid public http:// and https:// web seeds"
        )

        let rejectedBadTrackers = [
            "http://127.0.0.1:8080/announce",
            "http://[::ffff:10.0.0.1]/announce",
            "http://metadata.google.internal/announce",
            "udp://tracker-no-port.example.org/announce",
            "ftp://tracker.example.org/announce",
            "https://tracker2.example.org/announce", // duplicate
            "https://a.example.org/ann,https://b.example.org/ann", // comma injection
            ""
        ].allSatisfy { !vm.addExtraTracker($0, policy: .production) && vm.extraNetworkInputError != nil }
        check(
            rejectedBadTrackers && vm.extraTrackers.count == 3,
            "B-10-4.11: LinkDownloadViewModel rejects local/private/duplicate/invalid/comma-injected trackers"
        )

        let rejectedBadSeeds = [
            "http://127.0.0.1/file.bin",
            "http://169.254.169.254/latest/meta-data/",
            "udp://mirror.example.org:6969/files/",
            "https://mirror2.example.org/files/", // duplicate
            "not-a-url"
        ].allSatisfy { !vm.addExtraWebSeed($0, policy: .production) && vm.extraNetworkInputError != nil }
        check(
            rejectedBadSeeds && vm.extraWebSeeds.count == 2,
            "B-10-4.12: LinkDownloadViewModel rejects local/private/duplicate/non-HTTP web seeds"
        )

        // Private torrent blocks ALL additions
        let privateVM = LinkDownloadViewModel(
            registry: ProviderRegistry(registerBuiltIns: false),
            cookieStore: NoopCookieStore(),
            torrentService: NoopTorrentMetadataFetcher(),
            torrentPolicy: .production
        )
        privateVM.destinationDirectory = b104Dir
        privateVM.loadTorrentFile(privateTorrentURL)
        let privateTrackerAdded = privateVM.addExtraTracker("https://tracker.example.org/announce", policy: .production)
        let privateSeedAdded = privateVM.addExtraWebSeed("https://mirror.example.org/files/", policy: .production)
        check(
            !privateVM.canAddExtraTorrentSources
                && !privateTrackerAdded
                && !privateSeedAdded
                && privateVM.extraTrackers.isEmpty
                && privateVM.extraWebSeeds.isEmpty
                && privateVM.currentTorrentNetworkOverrides == nil,
            "B-10-4.13: Private torrent blocks all extra tracker and web seed additions"
        )

        // 5. TorrentDownloadEngine.injectingExtraWebSeeds(_:into:)
        let originalParsed = try? BencodeParser.parse(publicFixture.data)
        let injected = TorrentDownloadEngine.injectingExtraWebSeeds(
            ["https://new-mirror.example.org/files/", "https://existing-mirror.example.org/files/"],
            into: publicFixture.data
        )
        let injectedParsed = injected.flatMap { try? BencodeParser.parse($0) }
        let reparsedMeta = injected.flatMap {
            try? TorrentMetadataParser.parse(data: $0, sourceKind: .torrentFile, policy: .production)
        }
        let extractedURLs = injected.map { TorrentDownloadEngine.extractNetworkURLs(from: $0) }
        check(
            injected != nil
                && originalParsed?.infoBytes != nil
                && injectedParsed?.infoBytes == originalParsed?.infoBytes
                && reparsedMeta?.infoHash == publicFixture.infoHash,
            "B-10-4.14: injectingExtraWebSeeds preserves byte-for-byte info dictionary and exact infoHash"
        )
        check(
            extractedURLs?.webSeeds == [
                "https://existing-mirror.example.org/files/",
                "https://new-mirror.example.org/files/"
            ],
            "B-10-4.15: injectingExtraWebSeeds keeps existing url-list entries, appends new ones without duplicates"
        )

        let privateInjected = TorrentDownloadEngine.injectingExtraWebSeeds(
            ["https://new-mirror.example.org/files/"],
            into: privateFixture.data
        )
        check(
            privateInjected == nil,
            "B-10-4.16: injectingExtraWebSeeds returns nil and refuses mutation for private torrents"
        )

        // 6. DownloadManager + TorrentSessionStore 0600 network-overrides.json, retry/redownload copy, NEVER in history JSON
        let mgrDir = b104Dir.appendingPathComponent("mgr", isDirectory: true)
        let destDir = mgrDir.appendingPathComponent("dest", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let secretTracker = "https://secret-tracker.example.org/passkey-xyz987/announce"
        let secretSeed = "https://secret-seed.example.org/token-abc654/files/"
        let overrides = TorrentNetworkOverrides(
            extraTrackers: [secretTracker],
            extraWebSeeds: [secretSeed]
        )

        let historyURL = mgrDir.appendingPathComponent("download-history.json")
        let store = TorrentSessionStore(root: mgrDir.appendingPathComponent("torrents", isDirectory: true))
        let engine = MockControllableTorrentEngine()
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            torrentEngine: engine,
            torrentStore: store,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )

        let req = makeTorrentRequest(
            fixture: publicFixture,
            destinationDirectory: destDir,
            networkOverrides: overrides
        )
        let job1ID = manager.enqueue([req]).first!
        _ = await waitUntil { engine.startedIDs.contains(job1ID) }

        let overridesFileURL = store.networkOverridesURL(job1ID)
        let perms = posixPermissions(at: overridesFileURL)
        check(
            FileManager.default.fileExists(atPath: overridesFileURL.path)
                && perms == 0o600
                && store.loadNetworkOverrides(job1ID) == overrides,
            "B-10-4.17: Extra trackers & web seeds saved in 0600 network-overrides.json"
        )

        // Fail job1 -> in-place retry -> verify overrides preserved on same job
        let startsBeforeB104Retry = engine.startCounts[job1ID, default: 0]
        engine.fail(jobID: job1ID, message: "transient failure")
        _ = await waitUntil { manager.jobs.first(where: { $0.id == job1ID })?.status == .failed }

        let job2ID = manager.retry(jobID: job1ID)
        if let job2ID {
            _ = await waitUntil {
                engine.startCounts[job2ID, default: 0] > startsBeforeB104Retry
                    && engine.isHolding(job2ID)
            }
        }
        check(
            job2ID == job1ID
                && job2ID.flatMap { store.loadNetworkOverrides($0) } == overrides
                && job2ID.flatMap { posixPermissions(at: store.networkOverridesURL($0)) } == 0o600,
            "B-10-4.18: retry(jobID:) preserves 0600 network-overrides.json in place"
        )

        // Complete job2 -> redownload -> verify overrides copied to job3
        var job3ID: UUID?
        if let job2ID {
            engine.finish(jobID: job2ID)
            _ = await waitUntil { manager.jobs.first(where: { $0.id == job2ID })?.status == .completed }
            job3ID = manager.redownload(jobID: job2ID)
            if let job3ID {
                _ = await waitUntil { engine.startedIDs.contains(job3ID) }
                engine.finish(jobID: job3ID)
                _ = await waitUntil { manager.jobs.first(where: { $0.id == job3ID })?.status == .completed }
            }
        }
        check(
            job3ID != nil
                && job3ID.flatMap { store.loadNetworkOverrides($0) } == overrides
                && job3ID.flatMap { posixPermissions(at: store.networkOverridesURL($0)) } == 0o600,
            "B-10-4.19: redownload(jobID:) copies 0600 network-overrides.json to new job"
        )

        let historyRaw = (try? String(contentsOf: historyURL, encoding: .utf8)) ?? ""
        check(
            !historyRaw.isEmpty
                && !historyRaw.contains("secret-tracker.example.org")
                && !historyRaw.contains("passkey-xyz987")
                && !historyRaw.contains("secret-seed.example.org")
                && !historyRaw.contains("token-abc654"),
            "B-10-4.20: Extra trackers & web seeds NEVER appear in download-history.json"
        )
    }

    // MARK: - B-10-5

    @MainActor
    private static func verifyB105(
        tempRoot: URL,
        check: (Bool, String) -> Void
    ) async {
        let b105Dir = tempRoot.appendingPathComponent("b105", isDirectory: true)
        let storeRoot = b105Dir.appendingPathComponent("store-unit", isDirectory: true)
        let outsideDir = b105Dir.appendingPathComponent("outside-victim", isDirectory: true)
        try? FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let store = TorrentSessionStore(root: storeRoot)

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let oldDate = fixedNow.addingTimeInterval(-40 * 86_400)
        let recentDate = fixedNow.addingTimeInterval(-2 * 86_400)

        let protectedID = UUID()
        let oldCompletedID = UUID()
        let recentCompletedID = UUID()
        let symlinkUUID = UUID()

        let protectedData = Data(repeating: 0x11, count: 1000)
        let oldData = Data(repeating: 0x22, count: 1234)
        let recentData = Data(repeating: 0x33, count: 567)

        try? store.saveSource(protectedID, data: protectedData)
        try? store.saveSource(oldCompletedID, data: oldData)
        try? store.saveSource(recentCompletedID, data: recentData)

        // Apply explicit old/recent timestamps on BOTH file and directory (newestModificationDate checks both!)
        setModificationDate(oldDate, at: store.sourceURL(oldCompletedID))
        setModificationDate(oldDate, at: store.jobDirectory(oldCompletedID))
        setModificationDate(recentDate, at: store.sourceURL(recentCompletedID))
        setModificationDate(recentDate, at: store.jobDirectory(recentCompletedID))

        // Create dht.dat and dht6.dat
        try? Data("dht4-state".utf8).write(to: store.dhtFileURL)
        try? Data("dht6-state".utf8).write(to: store.dht6FileURL)

        // Create external victim file + symlink named as UUID inside storeRoot
        let victimFile = outsideDir.appendingPathComponent("important-user-data.txt")
        try? Data("do-not-delete".utf8).write(to: victimFile)
        setModificationDate(oldDate, at: victimFile)
        setModificationDate(oldDate, at: outsideDir)
        let symlinkEntry = store.jobDirectory(symlinkUUID)
        try? FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: outsideDir)

        // 1. cleanableSummary with olderThanDays: 30
        let summary30 = store.cleanableSummary(
            protectedJobIDs: [protectedID],
            olderThanDays: 30,
            now: fixedNow
        )
        check(
            summary30.directoryCount == 1 && summary30.totalBytes == Int64(oldData.count),
            "B-10-5.1: cleanableSummary(olderThanDays: 30) counts only 40-day-old completed dir with exact bytes"
        )

        // 2. cleanableSummary without age threshold
        let summaryAll = store.cleanableSummary(
            protectedJobIDs: [protectedID],
            olderThanDays: nil,
            now: fixedNow
        )
        check(
            summaryAll.directoryCount == 2
                && summaryAll.totalBytes == Int64(oldData.count + recentData.count),
            "B-10-5.2: cleanableSummary(olderThanDays: nil) counts both completed dirs, protects protectedJobIDs, dht.dat, dht6.dat and ignores symlinks"
        )

        // 3. pruneCompletedDirectories(olderThanDays: 30)
        let pruned30 = store.pruneCompletedDirectories(
            protectedJobIDs: [protectedID],
            olderThanDays: 30,
            now: fixedNow
        )
        check(
            pruned30.directoryCount == 1
                && pruned30.totalBytes == Int64(oldData.count)
                && !FileManager.default.fileExists(atPath: store.jobDirectory(oldCompletedID).path)
                && FileManager.default.fileExists(atPath: store.jobDirectory(recentCompletedID).path)
                && FileManager.default.fileExists(atPath: store.jobDirectory(protectedID).path),
            "B-10-5.3: pruneCompletedDirectories(olderThanDays: 30) removes only old completed dir and keeps recent + protected"
        )

        // 4. pruneCompletedDirectories(olderThanDays: nil)
        let prunedRest = store.pruneCompletedDirectories(
            protectedJobIDs: [protectedID],
            olderThanDays: nil,
            now: fixedNow
        )
        check(
            prunedRest.directoryCount == 1
                && prunedRest.totalBytes == Int64(recentData.count)
                && !FileManager.default.fileExists(atPath: store.jobDirectory(recentCompletedID).path)
                && FileManager.default.fileExists(atPath: store.jobDirectory(protectedID).path)
                && FileManager.default.fileExists(atPath: store.dhtFileURL.path)
                && FileManager.default.fileExists(atPath: store.dht6FileURL.path)
                && FileManager.default.fileExists(atPath: victimFile.path),
            "B-10-5.4: pruneCompletedDirectories protects protectedJobIDs, dht.dat, dht6.dat and never follows/removes symlinks or external files"
        )

        // 5. DownloadManager integration
        let mgrDir = b105Dir.appendingPathComponent("mgr", isDirectory: true)
        let destDir = mgrDir.appendingPathComponent("dest", isDirectory: true)
        let userTorrentsDir = mgrDir.appendingPathComponent("user-torrents", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: userTorrentsDir, withIntermediateDirectories: true)

        let mgrStore = TorrentSessionStore(root: mgrDir.appendingPathComponent("torrents", isDirectory: true))
        let mgrHistory = DownloadHistoryStore(fileURL: mgrDir.appendingPathComponent("history.json"))
        let engine = MockControllableTorrentEngine()
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: mgrHistory,
            torrentEngine: engine,
            torrentStore: mgrStore,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )

        func makeNamedFixture(_ label: String) -> TorrentFixture {
            makeTorrentFixture(
                name: "\(label).bin",
                files: [([], Data("\(label)-content-payload".utf8))]
            )
        }

        let fixA = makeNamedFixture("JobA-Completed")
        let fixB = makeNamedFixture("JobB-FailedRemove")
        let fixC = makeNamedFixture("JobC-CancelledAttention")
        let fixD = makeNamedFixture("JobD-Paused")
        let fixE = makeNamedFixture("JobE-Active")
        let fixF = makeNamedFixture("JobF-Queued")
        let fixG = makeNamedFixture("JobG-FailedPrune")
        let fixH = makeNamedFixture("JobH-ClearHistory")

        // User's original .torrent file and downloaded payload on disk (must NEVER be touched!)
        let userTorrentFile = userTorrentsDir.appendingPathComponent("JobA-Completed.torrent")
        try? fixA.data.write(to: userTorrentFile)
        let userDownloadedFile = destDir.appendingPathComponent(fixA.plan.rootName)
        try? Data("downloaded-user-payload".utf8).write(to: userDownloadedFile)

        // Job A -> completed
        let idA = manager.enqueue([makeTorrentRequest(fixture: fixA, destinationDirectory: destDir)]).first!
        _ = await waitUntil { engine.startedIDs.contains(idA) }
        engine.finish(jobID: idA)
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idA })?.status == .completed }

        // Job B -> failed
        let idB = manager.enqueue([makeTorrentRequest(fixture: fixB, destinationDirectory: destDir)]).first!
        _ = await waitUntil { engine.startedIDs.contains(idB) }
        engine.fail(jobID: idB, message: "error B")
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idB })?.status == .failed }

        // Job C -> cancelled
        let idC = manager.enqueue([makeTorrentRequest(fixture: fixC, destinationDirectory: destDir)]).first!
        _ = await waitUntil { engine.startedIDs.contains(idC) }
        await manager.cancel(jobID: idC)
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idC })?.status == .cancelled }

        // Job D -> paused (protected)
        let idD = manager.enqueue([makeTorrentRequest(fixture: fixD, destinationDirectory: destDir)]).first!
        _ = await waitUntil { engine.startedIDs.contains(idD) }
        engine.emitDownloading(jobID: idD, bytes: 8, total: 24)
        await manager.pause(jobID: idD)
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idD })?.status == .paused }

        // Job E -> active downloading (protected), Job F -> queued (protected)
        let idE = manager.enqueue([makeTorrentRequest(fixture: fixE, destinationDirectory: destDir)]).first!
        _ = await waitUntil { engine.startedIDs.contains(idE) }
        engine.emitDownloading(jobID: idE, bytes: 8, total: 24)
        let idF = manager.enqueue([makeTorrentRequest(fixture: fixF, destinationDirectory: destDir)]).first!

        check(
            manager.protectedTorrentJobIDs == Set([idB, idD, idE, idF]),
            "B-10-5.5: protectedTorrentJobIDs contains failed/interrupted, paused, active and queued torrent jobs"
        )

        // removeJob on terminal Job B removes ONLY Job B's private directory
        let removedProtected = manager.removeJob(jobID: idD)
        let removedB = manager.removeJob(jobID: idB)
        check(
            !removedProtected
                && removedB
                && !FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idB).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idA).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idD).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idE).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idF).path),
            "B-10-5.6: removeJob removes terminal torrent's private dir and refuses to remove protected/paused jobs"
        )

        // clearAttentionJobs removes Job C's private dir while preserving completed + protected
        manager.clearAttentionJobs()
        check(
            !FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idC).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idA).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idD).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idE).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idF).path),
            "B-10-5.7: clearAttentionJobs removes cancelled/failed private dirs while keeping completed & protected dirs"
        )

        // cleanupCompletedTorrentMetadata prunes Job A's private dir & makes canRedownload(jobA) == false
        let jobABefore = manager.jobs.first { $0.id == idA }!
        let canRedownloadBefore = manager.canRedownload(jobABefore)
        let cacheBefore = manager.torrentMetadataCacheSummary()
        let cleaned = manager.cleanupCompletedTorrentMetadata()
        let canRedownloadAfter = manager.canRedownload(jobABefore)
        check(
            canRedownloadBefore
                && cacheBefore.directoryCount == 1
                && cleaned.directoryCount == 1
                && cleaned.totalBytes > 0
                && !mgrStore.hasSource(idA)
                && !canRedownloadAfter,
            "B-10-5.8: cleanupCompletedTorrentMetadata prunes completed job dir and flips canRedownload to false"
        )
        check(
            FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idD).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idE).path)
                && FileManager.default.fileExists(atPath: mgrStore.jobDirectory(idF).path)
                && FileManager.default.fileExists(atPath: userTorrentFile.path)
                && FileManager.default.fileExists(atPath: userDownloadedFile.path),
            "B-10-5.9: cleanupCompletedTorrentMetadata protects active/paused/queued dirs and NEVER touches user .torrent or downloaded files"
        )

        // Test canRetry -> false after pruning a failed job's private source.torrent
        let retryDir = b105Dir.appendingPathComponent("retry-prune", isDirectory: true)
        let retryDest = retryDir.appendingPathComponent("dest", isDirectory: true)
        try? FileManager.default.createDirectory(at: retryDest, withIntermediateDirectories: true)
        let retryStore = TorrentSessionStore(root: retryDir.appendingPathComponent("torrents", isDirectory: true))
        let retryEngine = MockControllableTorrentEngine()
        let retryManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: retryDir.appendingPathComponent("history.json")),
            torrentEngine: retryEngine,
            torrentStore: retryStore,
            maxConcurrentTorrentDownloads: 1,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        let idG = retryManager.enqueue([makeTorrentRequest(fixture: fixG, destinationDirectory: retryDest)]).first!
        _ = await waitUntil { retryEngine.startedIDs.contains(idG) }
        retryEngine.fail(jobID: idG, message: "error G")
        _ = await waitUntil { retryManager.jobs.first(where: { $0.id == idG })?.status == .failed }

        let jobG = retryManager.jobs.first { $0.id == idG }!
        let canRetryBefore = retryManager.canRetry(jobG)
        let prunedG = retryManager.cleanupCompletedTorrentMetadata()
        let canRetryAfterCleanup = retryManager.canRetry(jobG)
        _ = retryStore.removeJobDirectory(idG)
        let canRetryAfterDelete = retryManager.canRetry(jobG)
        check(
            canRetryBefore && prunedG.directoryCount == 0 && canRetryAfterCleanup && !canRetryAfterDelete,
            "B-10-5.10: cleanupCompletedTorrentMetadata preserves failed torrent source.torrent for retry, and canRetry returns false if source is removed"
        )

        // Test clearHistory removes terminal Job H's private dir while preserving protected D, E, F
        // First pause/finish? Use retryManager with a completed Job H + paused Job P to test clearHistory cleanly!
        let idH = retryManager.enqueue([makeTorrentRequest(fixture: fixH, destinationDirectory: retryDest)]).first!
        _ = await waitUntil { retryEngine.startedIDs.contains(idH) }
        retryEngine.finish(jobID: idH)
        _ = await waitUntil { retryManager.jobs.first(where: { $0.id == idH })?.status == .completed }

        let fixP = makeNamedFixture("JobP-Protected")
        let idP = retryManager.enqueue([makeTorrentRequest(fixture: fixP, destinationDirectory: retryDest)]).first!
        _ = await waitUntil { retryEngine.startedIDs.contains(idP) }
        retryEngine.emitDownloading(jobID: idP, bytes: 4, total: 16)
        await retryManager.pause(jobID: idP)
        _ = await waitUntil { retryManager.jobs.first(where: { $0.id == idP })?.status == .paused }

        let hDirBeforeClear = FileManager.default.fileExists(atPath: retryStore.jobDirectory(idH).path)
        retryManager.clearHistory()
        check(
            hDirBeforeClear
                && !FileManager.default.fileExists(atPath: retryStore.jobDirectory(idH).path)
                && FileManager.default.fileExists(atPath: retryStore.jobDirectory(idP).path)
                && FileManager.default.fileExists(atPath: userTorrentFile.path)
                && FileManager.default.fileExists(atPath: userDownloadedFile.path),
            "B-10-5.11: clearHistory removes terminal torrent private dirs while keeping protected unfinished dirs and user files"
        )

        // Clean up active mock tasks on manager before exiting
        engine.finish(jobID: idE)
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idE })?.status == .completed }
        _ = await waitUntil { engine.startedIDs.contains(idF) }
        engine.finish(jobID: idF)
        _ = await waitUntil { manager.jobs.first(where: { $0.id == idF })?.status == .completed }
    }

    // MARK: - B-10-6

    @MainActor
    private static func verifyB106(
        tempRoot: URL,
        check: (Bool, String) -> Void
    ) async {
        let b106Dir = tempRoot.appendingPathComponent("b106", isDirectory: true)
        try? FileManager.default.createDirectory(at: b106Dir, withIntermediateDirectories: true)
        let fakeAria2 = b106Dir.appendingPathComponent("aria2c-fake", isDirectory: false)
        try? Data("#!/bin/sh\n".utf8).write(to: fakeAria2)

        func makeJob(
            fixture: TorrentFixture,
            destDir: URL,
            allowOverwrite: Bool = false,
            torrentResume: Bool = false,
            store: TorrentSessionStore
        ) -> (DownloadJob, TorrentJobInfo) {
            let info = TorrentJobInfo(
                metadata: fixture.metadata,
                selectedIndices: fixture.metadata.files.map(\.index),
                output: fixture.plan
            )
            let destURL = destDir.appendingPathComponent(
                fixture.plan.rootName,
                isDirectory: fixture.plan.isDirectory
            )
            var meta: [String: String] = ["infoHash": fixture.infoHash]
            if torrentResume {
                meta["torrentResume"] = "true"
            }
            let job = DownloadJob(
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(fixture.infoHash)",
                name: fixture.plan.rootName,
                isDirectory: fixture.plan.isDirectory,
                destinationURL: destURL,
                expectedSize: info.selectedSize,
                allowOverwrite: allowOverwrite,
                metadata: meta,
                torrent: info
            )
            try? store.saveSource(job.id, data: fixture.data)
            return (job, info)
        }

        // 1. Early aria2 crash (exitCode=1) with sparse file having st_size == file.length + .aria2 -> MUST fail
        let crashPayload = Data(repeating: 0xAA, count: 32768)
        let crashFixture = makeTorrentFixture(
            name: "SparseCrash.bin",
            files: [([], crashPayload)],
            announce: nil
        )
        do {
            let caseDir = b106Dir.appendingPathComponent("crash-with-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, info) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let controlURL = destDir.appendingPathComponent("\(info.output.controlName).aria2")
            let gate = AsyncGate()
            let rpc = MockTorrentRPCClient(
                behavior: .sequence([
                    Aria2TorrentStatus(dictionary: [
                        "gid": "1", "status": "active", "totalLength": "32768",
                        "completedLength": "16384", "downloadSpeed": "1024",
                        "connections": "1", "seeder": "false", "verifyIntegrityPending": "false"
                    ])!
                ], fallbackError: .unavailable("crashed")),
                onPoll: { poll in
                    if poll >= 1 {
                        await gate.open()
                    }
                }
            )
            let runner = MockTorrentProcessRunner { _ in
                writeSparseFile(at: job.destinationURL, length: 32768)
                try? makeControlFileData(infoHashHex: crashFixture.infoHash).write(to: controlURL)
                await gate.wait()
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )
            var caughtError: TorrentEngineError?
            do {
                try await engine.download(job: job) { _ in }
            } catch let error as TorrentEngineError {
                caughtError = error
            } catch {
                caughtError = nil
            }
            check(
                caughtError == .processFailed(1),
                "B-10-6.1: Non-zero aria2 exit (1) with sparse file st_size == file.length fails with .processFailed(1) (never .completed)"
            )
        }

        // 2. Crash <1s without .aria2 on disk and sparse file st_size == file.length -> MUST fail
        do {
            let caseDir = b106Dir.appendingPathComponent("crash-no-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, _) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let rpc = MockTorrentRPCClient(behavior: .failPollImmediately)
            let runner = MockTorrentProcessRunner { _ in
                writeSparseFile(at: job.destinationURL, length: 32768)
                return ProcessResult(exitCode: 139, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )
            var caughtError: TorrentEngineError?
            do {
                try await engine.download(job: job) { _ in }
            } catch let error as TorrentEngineError {
                caughtError = error
            } catch {
                caughtError = nil
            }
            check(
                caughtError == .processFailed(139),
                "B-10-6.2: Non-zero aria2 exit (139) without .aria2 and sparse file fails with .processFailed(139)"
            )
        }

        // 3. Process exits 0 without ever reporting isComplete while .aria2 still exists -> MUST fail
        do {
            let caseDir = b106Dir.appendingPathComponent("exit0-with-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, info) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let controlURL = destDir.appendingPathComponent("\(info.output.controlName).aria2")
            let rpc = MockTorrentRPCClient(behavior: .failPollImmediately)
            let runner = MockTorrentProcessRunner { _ in
                writeSparseFile(at: job.destinationURL, length: 32768)
                try? makeControlFileData(infoHashHex: crashFixture.infoHash).write(to: controlURL)
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )
            var caughtError: TorrentEngineError?
            do {
                try await engine.download(job: job) { _ in }
            } catch let error as TorrentEngineError {
                caughtError = error
            } catch {
                caughtError = nil
            }
            check(
                caughtError == .downloadFailed(nil),
                "B-10-6.3: Exit 0 without RPC isComplete while .aria2 remains on disk fails with .downloadFailed"
            )
        }

        // 4. Full torrent where .aria2 still exists on disk fails verifyResult even if RPC reported complete
        do {
            let caseDir = b106Dir.appendingPathComponent("verify-rejects-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, info) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let controlURL = destDir.appendingPathComponent("\(info.output.controlName).aria2")
            let gate = AsyncGate()
            let rpc = MockTorrentRPCClient(
                behavior: .sequence([
                    Aria2TorrentStatus(dictionary: [
                        "gid": "1", "status": "complete", "totalLength": "32768",
                        "completedLength": "32768", "seeder": "false", "verifyIntegrityPending": "false"
                    ])!
                ], fallbackError: .unavailable("closed")),
                onShutdown: { _ in
                    await gate.open()
                }
            )
            let runner = MockTorrentProcessRunner { _ in
                try? crashPayload.write(to: job.destinationURL)
                try? makeControlFileData(infoHashHex: crashFixture.infoHash).write(to: controlURL)
                await gate.wait()
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )
            var caughtVerification = false
            do {
                try await engine.download(job: job) { _ in }
            } catch TorrentEngineError.verificationFailed {
                caughtVerification = true
            } catch {
                caughtVerification = false
            }
            check(
                caughtVerification,
                "B-10-6.4: Full torrent fails verifyResult with .verificationFailed if .aria2 still exists on disk"
            )
        }

        // 5. Legitimate fast-completion (seed-time=0, exitCode=0, .aria2 deleted before poll) succeeds
        do {
            let caseDir = b106Dir.appendingPathComponent("fast-complete", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, _) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let rpc = MockTorrentRPCClient(behavior: .failPollImmediately)
            let runner = MockTorrentProcessRunner { _ in
                try? crashPayload.write(to: job.destinationURL)
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )
            var succeeded = false
            do {
                try await engine.download(job: job) { _ in }
                succeeded = true
            } catch {
                succeeded = false
            }
            check(
                succeeded,
                "B-10-6.5: Fast completion (exitCode=0, no .aria2, verified file sizes) succeeds cleanly"
            )
        }

        // 6. Single-file resume without .aria2 (seeding reboot / <1s crash) keeps file and passes --check-integrity=true
        let singlePayload = Data(repeating: 0xAB, count: 32768)
        let singleFixture = makeTorrentFixture(
            name: "SeedingSingle.bin",
            files: [([], singlePayload)],
            announce: nil
        )
        do {
            let caseDir = b106Dir.appendingPathComponent("resume-single-no-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))

            for allowOverwrite in [false, true] {
                let (job, info) = makeJob(
                    fixture: singleFixture,
                    destDir: destDir,
                    allowOverwrite: allowOverwrite,
                    torrentResume: true,
                    store: store
                )
                try? singlePayload.write(to: job.destinationURL)

                let runner = MockTorrentProcessRunner { _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
                }
                let rpc = MockTorrentRPCClient(behavior: .failPollImmediately)
                let engine = TorrentDownloadEngine(
                    locator: { fakeAria2 },
                    store: store,
                    settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                    policy: .debugForTesting,
                    runner: runner,
                    proxyFactory: { _ in MockTorrentProxy() },
                    rpcFactory: { _ in rpc }
                )

                let prep = try? engine.prepareDestination(job: job, info: info)
                let fileIntactAfterPrep = (try? Data(contentsOf: job.destinationURL)) == singlePayload

                var downloadOK = false
                do {
                    try await engine.download(job: job) { _ in }
                    downloadOK = true
                } catch {
                    downloadOK = false
                }
                let capturedArgs = await runner.lastArguments()
                let fileIntactAfterDownload = (try? Data(contentsOf: job.destinationURL)) == singlePayload

                check(
                    prep == TorrentDownloadEngine.DestinationPreparation(controlExists: false, shouldVerifyExisting: true)
                        && fileIntactAfterPrep
                        && downloadOK
                        && capturedArgs.contains("--check-integrity=true")
                        && fileIntactAfterDownload,
                    "B-10-6.6 (allowOverwrite=\(allowOverwrite)): Single-file resume without .aria2 preserves data and passes --check-integrity=true"
                )
            }
        }

        // 7. Multi-file resume without .aria2 (seeding reboot / <1s crash) keeps non-empty folder and passes --check-integrity=true
        let multiFileA = Data(repeating: 0xCD, count: 16384)
        let multiFileB = Data(repeating: 0xEF, count: 16384)
        let multiFixture = makeTorrentFixture(
            name: "SeedingMulti",
            files: [(["a.bin"], multiFileA), (["sub", "b.bin"], multiFileB)],
            announce: nil
        )
        do {
            let caseDir = b106Dir.appendingPathComponent("resume-multi-no-ctrl", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))

            for allowOverwrite in [false, true] {
                let (job, info) = makeJob(
                    fixture: multiFixture,
                    destDir: destDir,
                    allowOverwrite: allowOverwrite,
                    torrentResume: true,
                    store: store
                )
                let subDir = job.destinationURL.appendingPathComponent("sub", isDirectory: true)
                try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
                let urlA = job.destinationURL.appendingPathComponent("a.bin")
                let urlB = subDir.appendingPathComponent("b.bin")
                try? multiFileA.write(to: urlA)
                try? multiFileB.write(to: urlB)

                let runner = MockTorrentProcessRunner { _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
                }
                let rpc = MockTorrentRPCClient(behavior: .failPollImmediately)
                let engine = TorrentDownloadEngine(
                    locator: { fakeAria2 },
                    store: store,
                    settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                    policy: .debugForTesting,
                    runner: runner,
                    proxyFactory: { _ in MockTorrentProxy() },
                    rpcFactory: { _ in rpc }
                )

                let prep = try? engine.prepareDestination(job: job, info: info)
                let filesIntactAfterPrep = (try? Data(contentsOf: urlA)) == multiFileA
                    && (try? Data(contentsOf: urlB)) == multiFileB

                var downloadOK = false
                do {
                    try await engine.download(job: job) { _ in }
                    downloadOK = true
                } catch {
                    downloadOK = false
                }
                let capturedArgs = await runner.lastArguments()
                let filesIntactAfterDownload = (try? Data(contentsOf: urlA)) == multiFileA
                    && (try? Data(contentsOf: urlB)) == multiFileB

                check(
                    prep == TorrentDownloadEngine.DestinationPreparation(controlExists: false, shouldVerifyExisting: true)
                        && filesIntactAfterPrep
                        && downloadOK
                        && capturedArgs.contains("--check-integrity=true")
                        && filesIntactAfterDownload,
                    "B-10-6.7 (allowOverwrite=\(allowOverwrite)): Multi-file non-empty folder resume without .aria2 preserves files and passes --check-integrity=true"
                )
            }
        }

        // 8. Fresh download (torrentResume != "true") into occupied path still throws .destinationExists
        do {
            let caseDir = b106Dir.appendingPathComponent("fresh-occupied", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                policy: .debugForTesting
            )

            let (freshSingleJob, freshSingleInfo) = makeJob(
                fixture: singleFixture,
                destDir: destDir,
                allowOverwrite: false,
                torrentResume: false,
                store: store
            )
            try? singlePayload.write(to: freshSingleJob.destinationURL)
            var singleThrewExists = false
            do {
                _ = try engine.prepareDestination(job: freshSingleJob, info: freshSingleInfo)
            } catch TorrentEngineError.destinationExists {
                singleThrewExists = true
            } catch {
                singleThrewExists = false
            }

            let (freshMultiJob, freshMultiInfo) = makeJob(
                fixture: multiFixture,
                destDir: destDir,
                allowOverwrite: false,
                torrentResume: false,
                store: store
            )
            let subDir = freshMultiJob.destinationURL.appendingPathComponent("sub", isDirectory: true)
            try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            try? multiFileA.write(to: freshMultiJob.destinationURL.appendingPathComponent("a.bin"))
            var multiThrewExists = false
            do {
                _ = try engine.prepareDestination(job: freshMultiJob, info: freshMultiInfo)
            } catch TorrentEngineError.destinationExists {
                multiThrewExists = true
            } catch {
                multiThrewExists = false
            }

            let (freshMultiOverwriteJob, freshMultiOverwriteInfo) = makeJob(
                fixture: multiFixture,
                destDir: destDir,
                allowOverwrite: true,
                torrentResume: false,
                store: store
            )
            var multiOverwriteThrewExists = false
            do {
                _ = try engine.prepareDestination(job: freshMultiOverwriteJob, info: freshMultiOverwriteInfo)
            } catch TorrentEngineError.destinationExists {
                multiOverwriteThrewExists = true
            } catch {
                multiOverwriteThrewExists = false
            }

            check(
                singleThrewExists
                    && multiThrewExists
                    && multiOverwriteThrewExists
                    && FileManager.default.fileExists(atPath: freshSingleJob.destinationURL.path)
                    && FileManager.default.fileExists(atPath: freshMultiJob.destinationURL.appendingPathComponent("a.bin").path),
                "B-10-6.8: Fresh download without torrentResume into occupied single/multi destination throws .destinationExists safely"
            )
        }

        // 9. prepareForTermination() flushes active RPC sessions (saveSession + graceful shutdown)
        do {
            let caseDir = b106Dir.appendingPathComponent("termination", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))
            let (job, info) = makeJob(fixture: crashFixture, destDir: destDir, store: store)
            let controlURL = destDir.appendingPathComponent("\(info.output.controlName).aria2")
            let pollGate = AsyncGate()
            let shutdownGate = AsyncGate()

            let rpc = MockTorrentRPCClient(
                behavior: .activeUntilShutdown(completedLength: 16384, totalLength: 32768),
                onPoll: { poll in
                    if poll >= 1 {
                        await pollGate.open()
                    }
                },
                onShutdown: { _ in
                    try? makeControlFileData(infoHashHex: crashFixture.infoHash).write(to: controlURL)
                    await shutdownGate.open()
                }
            )
            let runner = MockTorrentProcessRunner { _ in
                writeSparseFile(at: job.destinationURL, length: 32768)
                await shutdownGate.wait()
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engine = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runner,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpc }
            )

            let downloadTask = Task {
                try await engine.download(job: job) { _ in }
            }
            await pollGate.wait()
            await engine.prepareForTermination()

            var caughtError: TorrentEngineError?
            do {
                try await downloadTask.value
            } catch let error as TorrentEngineError {
                caughtError = error
            } catch {
                caughtError = nil
            }
            let saves = await rpc.saveSessionCount
            let shutdowns = await rpc.shutdownForces
            check(
                saves == 1
                    && shutdowns == [false]
                    && caughtError == .downloadFailed(nil)
                    && FileManager.default.fileExists(atPath: controlURL.path),
                "B-10-6.9: prepareForTermination() saves session, requests graceful shutdown, preserves .aria2 and does not mark incomplete download .completed"
            )
        }

        // 10. Partial file selection: RPC-confirmed completion allows .aria2, unconfirmed exit 0 with .aria2 fails
        do {
            let caseDir = b106Dir.appendingPathComponent("partial-selection", isDirectory: true)
            let destDir = caseDir.appendingPathComponent("dest", isDirectory: true)
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let store = TorrentSessionStore(root: caseDir.appendingPathComponent("torrents", isDirectory: true))

            let partialInfo = TorrentJobInfo(
                metadata: multiFixture.metadata,
                selectedIndices: [1],
                output: multiFixture.plan
            )
            var partialJob = DownloadJob(
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(multiFixture.infoHash)",
                name: multiFixture.plan.rootName,
                isDirectory: true,
                destinationURL: destDir.appendingPathComponent(multiFixture.plan.rootName, isDirectory: true),
                expectedSize: partialInfo.selectedSize,
                allowOverwrite: false,
                metadata: ["infoHash": multiFixture.infoHash],
                torrent: partialInfo
            )
            try? store.saveSource(partialJob.id, data: multiFixture.data)
            let controlURL = destDir.appendingPathComponent("\(partialInfo.output.controlName).aria2")

            // 10a: RPC confirmed complete + partial selection -> succeeds even if .aria2 remains
            let gate = AsyncGate()
            let rpcConfirmed = MockTorrentRPCClient(
                behavior: .sequence([
                    Aria2TorrentStatus(dictionary: [
                        "gid": "1", "status": "complete", "totalLength": "32768",
                        "completedLength": "16384", "seeder": "false", "verifyIntegrityPending": "false"
                    ])!
                ], fallbackError: .unavailable("closed")),
                onShutdown: { _ in
                    await gate.open()
                }
            )
            let partialDestURL = partialJob.destinationURL
            let runnerConfirmed = MockTorrentProcessRunner { _ in
                try? FileManager.default.createDirectory(at: partialDestURL, withIntermediateDirectories: true)
                try? multiFileA.write(to: partialDestURL.appendingPathComponent("a.bin"))
                try? makeControlFileData(infoHashHex: multiFixture.infoHash).write(to: controlURL)
                await gate.wait()
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engineConfirmed = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runnerConfirmed,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpcConfirmed }
            )
            var confirmedOK = false
            do {
                try await engineConfirmed.download(job: partialJob) { _ in }
                confirmedOK = true
            } catch {
                confirmedOK = false
            }

            // 10b: RPC NEVER observed isComplete + .aria2 still exists -> fails even for partial selection
            partialJob.metadata["torrentResume"] = "true"
            let rpcUnconfirmed = MockTorrentRPCClient(behavior: .failPollImmediately)
            let runnerUnconfirmed = MockTorrentProcessRunner { _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
            let engineUnconfirmed = TorrentDownloadEngine(
                locator: { fakeAria2 },
                store: store,
                settingsProvider: { TorrentSettings(seedAfterDownload: false) },
                policy: .debugForTesting,
                runner: runnerUnconfirmed,
                proxyFactory: { _ in MockTorrentProxy() },
                rpcFactory: { _ in rpcUnconfirmed }
            )
            var unconfirmedError: TorrentEngineError?
            do {
                try await engineUnconfirmed.download(job: partialJob) { _ in }
            } catch let error as TorrentEngineError {
                unconfirmedError = error
            } catch {
                unconfirmedError = nil
            }

            check(
                confirmedOK && unconfirmedError == .downloadFailed(nil),
                "B-10-6.10: Partial selection passes when RPC confirms completion even with .aria2, and fails if RPC never observed completion while .aria2 exists"
            )
        }
    }
}

// MARK: - Test Doubles

private struct NoopCookieStore: MediaCookieStoreProtocol {
    func hasCookies(for platform: MediaPlatform) -> Bool { false }
    func save(cookies: String, for platform: MediaPlatform) throws {}
    func delete(for platform: MediaPlatform) throws {}
}

private struct NoopTorrentMetadataFetcher: TorrentMetadataFetching {
    func fetch(magnet: TorrentMagnet, timeout: TimeInterval) async throws -> TorrentMetadataResult {
        throw TorrentMetadataError.cancelled
    }
}

@MainActor
private final class MockSeedingTorrentEngine: PausableDownloadEngine, SeedingStoppableEngine {
    let kind: DownloadEngineKind = .torrent
    private(set) var activeJobID: UUID?
    private(set) var pausedJobIDs: [UUID] = []
    private(set) var stoppedSeedingJobIDs: [UUID] = []
    private var progressHandlers: [UUID: @MainActor @Sendable (DownloadEngineProgress) -> Void] = [:]
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        activeJobID = job.id
        progressHandlers[job.id] = progress
        defer {
            progressHandlers.removeValue(forKey: job.id)
            continuations.removeValue(forKey: job.id)
            if activeJobID == job.id {
                activeJobID = nil
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                continuations[job.id] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                self.continuations.removeValue(forKey: job.id)?.resume(throwing: CancellationError())
            }
        }
    }

    func emit(jobID: UUID, progress: DownloadEngineProgress) {
        progressHandlers[jobID]?(progress)
    }

    func pause(jobID: UUID) async {
        pausedJobIDs.append(jobID)
        continuations.removeValue(forKey: jobID)?.resume(throwing: TorrentEngineError.pausedByUser)
    }

    func stopSeeding(jobID: UUID) async {
        stoppedSeedingJobIDs.append(jobID)
        continuations.removeValue(forKey: jobID)?.resume(returning: ())
    }
}

@MainActor
private final class MockControllableTorrentEngine: PausableDownloadEngine, SeedingStoppableEngine {
    enum Behavior {
        case hold
        case fail(String)
    }

    let kind: DownloadEngineKind = .torrent
    private(set) var startedIDs: Set<UUID> = []
    private(set) var startCounts: [UUID: Int] = [:]
    private var behaviors: [UUID: Behavior] = [:]
    private var progressHandlers: [UUID: @MainActor @Sendable (DownloadEngineProgress) -> Void] = [:]
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]

    func isHolding(_ jobID: UUID) -> Bool {
        continuations[jobID] != nil
    }

    func setBehavior(for jobID: UUID, _ behavior: Behavior) {
        behaviors[jobID] = behavior
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        startedIDs.insert(job.id)
        startCounts[job.id, default: 0] += 1
        progressHandlers[job.id] = progress
        defer {
            progressHandlers.removeValue(forKey: job.id)
            continuations.removeValue(forKey: job.id)
        }

        if case .fail(let message)? = behaviors.removeValue(forKey: job.id) {
            throw TorrentEngineError.rpcFailed(message)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                continuations[job.id] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                self.continuations.removeValue(forKey: job.id)?.resume(throwing: CancellationError())
            }
        }
    }

    func emitDownloading(jobID: UUID, bytes: Int64, total: Int64) {
        progressHandlers[jobID]?(DownloadEngineProgress(
            bytes: bytes,
            totalBytes: total,
            speed: 1024,
            eta: 2,
            stage: .downloading
        ))
    }

    func finish(jobID: UUID) {
        continuations.removeValue(forKey: jobID)?.resume(returning: ())
    }

    func fail(jobID: UUID, message: String) {
        continuations.removeValue(forKey: jobID)?.resume(throwing: TorrentEngineError.rpcFailed(message))
    }

    func pause(jobID: UUID) async {
        continuations.removeValue(forKey: jobID)?.resume(throwing: TorrentEngineError.pausedByUser)
    }

    func stopSeeding(jobID: UUID) async {
        continuations.removeValue(forKey: jobID)?.resume(returning: ())
    }
}

private func writeSparseFile(at url: URL, length: Int64) {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    if let handle = try? FileHandle(forUpdating: url) {
        defer { try? handle.close() }
        if length > 0 {
            try? handle.seek(toOffset: UInt64(length - 1))
            try? handle.write(contentsOf: Data([0x7F]))
        }
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private struct MockTorrentProxy: TorrentProxyProtocol {
    var proxyURL: String { "http://mock:mock@127.0.0.1:1" }
    func stop() {}
}

private actor MockTorrentRPCClient: TorrentRPCClientProtocol {
    enum Behavior: Sendable {
        case sequence([Aria2TorrentStatus], fallbackError: Aria2RPCError)
        case activeUntilShutdown(completedLength: Int64, totalLength: Int64)
        case failPollImmediately
    }

    private var behavior: Behavior
    private(set) var pollCount = 0
    private(set) var saveSessionCount = 0
    private(set) var shutdownForces: [Bool] = []
    private var isShutDown = false
    private let onPoll: (@Sendable (Int) async -> Void)?
    private let onShutdown: (@Sendable (Bool) async -> Void)?

    init(
        behavior: Behavior,
        onPoll: (@Sendable (Int) async -> Void)? = nil,
        onShutdown: (@Sendable (Bool) async -> Void)? = nil
    ) {
        self.behavior = behavior
        self.onPoll = onPoll
        self.onShutdown = onShutdown
    }

    func waitUntilReady(timeout: TimeInterval) async throws {}

    func torrentStatus(gid: String) async throws -> Aria2TorrentStatus? {
        pollCount += 1
        let currentPoll = pollCount
        await onPoll?(currentPoll)
        if isShutDown {
            throw Aria2RPCError.unavailable("shutdown")
        }
        switch behavior {
        case .sequence(var items, let fallbackError):
            if !items.isEmpty {
                let next = items.removeFirst()
                behavior = .sequence(items, fallbackError: fallbackError)
                return next
            }
            throw fallbackError
        case .activeUntilShutdown(let completed, let total):
            return Aria2TorrentStatus(dictionary: [
                "gid": gid,
                "status": "active",
                "totalLength": "\(total)",
                "completedLength": "\(completed)",
                "downloadSpeed": "1024",
                "connections": "1",
                "seeder": "false",
                "verifyIntegrityPending": "false"
            ])
        case .failPollImmediately:
            throw Aria2RPCError.unavailable("exited")
        }
    }

    func saveSession() async throws {
        saveSessionCount += 1
    }

    func shutdown(force: Bool) async {
        shutdownForces.append(force)
        isShutDown = true
        await onShutdown?(force)
    }
}

private actor MockTorrentProcessRunner: ProcessRunning {
    private let handler: @Sendable ([String]) async throws -> ProcessResult
    private var capturedArguments: [String] = []

    init(handler: @escaping @Sendable ([String]) async throws -> ProcessResult) {
        self.handler = handler
    }

    func lastArguments() -> [String] {
        capturedArguments
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]?,
        onOutput: ProcessOutputHandler?
    ) async throws -> ProcessResult {
        capturedArguments = arguments
        return try await handler(arguments)
    }
}
