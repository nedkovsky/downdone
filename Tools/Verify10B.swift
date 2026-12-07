import CryptoKit
import Foundation

/// verify-10b: Этап 10.2 — обобщённая пауза/возобновление для файловых движков,
/// защита этапа постобработки yt-dlp, удаление и очистка завершённых/проблемных
/// заданий без удаления файлов на диске.
@main
struct Verify10B {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(
            timeout: TimeInterval = 30,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return condition()
        }

        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-stage10b-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        // MARK: - 1. canPause matrix

        print("— Матрица canPause по движкам, этапам и Accept-Ranges")
        do {
            let matrixHistory = testRoot.appendingPathComponent("matrix-history.json")
            let aria2 = Aria2DownloadEngine(allowLoopbackForTesting: true)
            let cloud = CloudPublicDownloadEngine(aria2: aria2) { _ in
                throw CloudPublicEngineError.directUnavailable
            }
            let webkit = WebKitDownloadEngine(coordinator: nil)
            let ytdlp = YTDLPDownloadEngine(
                service: YTDLPService(toolsProvider: StaticMediaTools(paths: nil))
            )
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: matrixHistory),
                publicEngine: PublicDownloadEngine(),
                aria2Engine: aria2,
                cloudPublicEngine: cloud,
                webKitEngine: webkit,
                ytdlpEngine: ytdlp,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            func makeJob(
                engine: DownloadEngineKind,
                status: DownloadStatus,
                stage: DownloadStage? = nil,
                metadata: [String: String] = [:]
            ) -> DownloadJob {
                var job = DownloadJob(
                    accountID: "test",
                    remoteName: "",
                    publicKey: engine == .publicHTTP ? "https://disk.yandex.ru/d/test" : nil,
                    providerID: engine == .torrent ? .torrent : (engine == .ytdlp ? .media : .http),
                    engineID: engine,
                    sourcePath: "https://example.com/file.bin",
                    name: "file.bin",
                    isDirectory: false,
                    destinationURL: testRoot.appendingPathComponent("matrix-\(UUID().uuidString).bin"),
                    expectedSize: 1024,
                    allowOverwrite: false,
                    metadata: metadata
                )
                job.status = status
                job.stage = stage
                return job
            }

            // aria2
            check(
                manager.canPause(makeJob(engine: .aria2, status: .downloading, metadata: ["acceptRanges": "true"])),
                "canPause: aria2 downloading с acceptRanges=true → true"
            )
            check(
                manager.canPause(makeJob(engine: .aria2, status: .preparing)),
                "canPause: aria2 preparing без acceptRanges → true"
            )
            check(
                !manager.canPause(makeJob(engine: .aria2, status: .downloading, metadata: ["acceptRanges": "false"])),
                "canPause: aria2 downloading с acceptRanges=false → false"
            )
            check(
                !manager.canPause(makeJob(engine: .aria2, status: .downloading, metadata: ["acceptRanges": "true", "browserDownload": "true"])),
                "canPause: aria2 с browserDownload=true → false"
            )
            check(
                !manager.canPause(makeJob(engine: .aria2, status: .queued, metadata: ["acceptRanges": "true"])),
                "canPause: aria2 queued → false"
            )
            check(
                !manager.canPause(makeJob(engine: .aria2, status: .paused, metadata: ["acceptRanges": "true"])),
                "canPause: aria2 paused → false"
            )
            check(
                !manager.canPause(makeJob(engine: .aria2, status: .completed, metadata: ["acceptRanges": "true"])),
                "canPause: aria2 completed → false"
            )

            // cloudPublic
            check(
                manager.canPause(makeJob(engine: .cloudPublic, status: .downloading, metadata: ["acceptRanges": "true"])),
                "canPause: cloudPublic downloading с acceptRanges=true → true"
            )
            check(
                !manager.canPause(makeJob(engine: .cloudPublic, status: .downloading, metadata: ["acceptRanges": "false"])),
                "canPause: cloudPublic downloading с acceptRanges=false → false"
            )

            // publicHTTP
            check(
                manager.canPause(makeJob(engine: .publicHTTP, status: .downloading)),
                "canPause: publicHTTP downloading → true"
            )
            check(
                !manager.canPause(makeJob(engine: .publicHTTP, status: .cancelled)),
                "canPause: publicHTTP cancelled → false"
            )

            // ytdlp
            for stage in [nil, DownloadStage.preparing, .downloading, .downloadingVideo, .downloadingAudio] {
                check(
                    manager.canPause(makeJob(engine: .ytdlp, status: .downloading, stage: stage)),
                    "canPause: ytdlp этап \(stage?.rawValue ?? "nil") → true"
                )
            }
            for stage in [DownloadStage.merging, .converting, .verifying, .finishing] {
                check(
                    !manager.canPause(makeJob(engine: .ytdlp, status: .downloading, stage: stage)),
                    "canPause: ytdlp этап \(stage.rawValue) → false"
                )
            }

            // torrent
            check(
                manager.canPause(makeJob(engine: .torrent, status: .downloading)),
                "canPause: torrent downloading → true"
            )

            // rclone & webkit — non-pausable
            check(
                !manager.canPause(makeJob(engine: .rclone, status: .downloading)),
                "canPause: rclone downloading → false"
            )
            check(
                !manager.canPause(makeJob(engine: .webkit, status: .downloading)),
                "canPause: webkit downloading → false"
            )
        }

        // MARK: - Local HTTP test server + aria2

        guard let aria2URL = Aria2Locator.currentExecutableURL() else {
            print("FAIL: aria2c не найден")
            exit(1)
        }

        let server: TestServer
        do {
            server = try TestServer()
        } catch {
            print("FAIL: локальный тестовый сервер не запустился: \(error.localizedDescription)")
            exit(1)
        }
        defer { server.stop() }

        let base = URL(string: "http://127.0.0.1:\(server.port)")!
        let resolver = HTTPResolver(allowLoopbackForTesting: true)
        let aria2Engine = Aria2DownloadEngine(
            resolver: resolver,
            locatorExecutable: { aria2URL },
            allowLoopbackForTesting: true
        )

        // MARK: - 2. Real Pause + Resume for .aria2

        print("— Пауза и возобновление .aria2 через локальный HTTP-сервер")
        do {
            let historyURL = testRoot.appendingPathComponent("aria2-pause-history.json")
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                aria2Engine: aria2Engine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let slowDestination = testRoot.appendingPathComponent("aria2-slow.bin")
            let queuedDestination = testRoot.appendingPathComponent("aria2-queued.txt")
            let ids = manager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: base.appendingPathComponent("slow-range").absoluteString,
                    name: "aria2-slow.bin",
                    isDirectory: false,
                    expectedSize: server.payloadSize,
                    destinationURL: slowDestination,
                    allowOverwrite: false,
                    metadata: ["domain": "127.0.0.1", "acceptRanges": "true"]
                ),
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: base.appendingPathComponent("attachment").absoluteString,
                    name: "aria2-queued.txt",
                    isDirectory: false,
                    expectedSize: 19,
                    destinationURL: queuedDestination,
                    allowOverwrite: false,
                    metadata: ["domain": "127.0.0.1", "acceptRanges": "false"]
                )
            ])
            let slowID = ids[0]
            let queuedID = ids[1]
            let aria2StateURL = URL(fileURLWithPath: slowDestination.path + ".aria2")

            let started = await waitUntil(timeout: 20) {
                let job = manager.jobs.first { $0.id == slowID }
                return job?.status == .downloading
                    && fileSize(slowDestination) > 100_000
                    && FileManager.default.fileExists(atPath: aria2StateURL.path)
            }
            check(started, "aria2: медленная загрузка началась и создала .aria2")
            if let activeSlow = manager.jobs.first(where: { $0.id == slowID }) {
                check(manager.canPause(activeSlow), "aria2: активное задание с Range можно поставить на паузу")
            }
            check(
                manager.jobs.first { $0.id == queuedID }?.status == .queued,
                "aria2: второе задание ждёт в очереди пока занят слот"
            )

            await manager.pause(jobID: slowID)

            let pausedJob = manager.jobs.first { $0.id == slowID }
            check(pausedJob?.status == .paused, "aria2: статус задания перешёл в .paused")
            check(FileManager.default.fileExists(atPath: aria2StateURL.path), "aria2: файл состояния .aria2 сохранён после паузы")
            check(
                (try? aria2StateURL.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true,
                "aria2: файл состояния .aria2 скрыт в Finder (UF_HIDDEN)"
            )
            check(fileSize(slowDestination) > 0, "aria2: частичный файл сохранён после паузы")

            let persistedPaused = DownloadHistoryStore(fileURL: historyURL).load().first { $0.id == slowID }
            check(persistedPaused?.status == .paused, "aria2: статус .paused записан в историю")

            let queuedCompleted = await waitUntil(timeout: 30) {
                manager.jobs.first { $0.id == queuedID }?.status == .completed
            }
            check(queuedCompleted, "aria2: пауза освободила слот, следующее задание завершилось")
            check(fileSize(queuedDestination) == 19, "aria2: файл второго задания скачан полностью")

            manager.resume(jobID: slowID)
            let resumedAfterCall = manager.jobs.first { $0.id == slowID }
            check(
                resumedAfterCall?.metadata["torrentResume"] == nil,
                "aria2: resume не выставляет torrentResume для не-торрента"
            )

            let slowCompleted = await waitUntil(timeout: 60) {
                manager.jobs.first { $0.id == slowID }?.status.isTerminal == true
            }
            check(
                slowCompleted && manager.jobs.first { $0.id == slowID }?.status == .completed,
                "aria2: возобновлённое задание завершилось со статусом .completed"
            )
            check(fileSize(slowDestination) == server.payloadSize, "aria2: итоговый размер файла совпадает")
            check(sha256(slowDestination) == server.payloadSHA256, "aria2: SHA-256 после паузы и возобновления совпадает")
        }

        // MARK: - 3. Real Pause + Resume for .cloudPublic

        print("— Пауза и возобновление .cloudPublic (во время aria2 и во время resolve)")
        do {
            let resolveCounter = CounterBox()
            let resolveGate = AsyncGate()
            let shouldHoldResolve = FlagBox()

            let cloudEngine = CloudPublicDownloadEngine(aria2: aria2Engine) { source in
                resolveCounter.increment()
                if shouldHoldResolve.get() {
                    await resolveGate.wait()
                }
                return ResolvedLink(
                    providerID: .googleDrive,
                    originalURL: source,
                    normalizedURL: source,
                    resourceType: .file,
                    name: "cloud-slow.bin",
                    size: server.payloadSize,
                    metadata: ["acceptRanges": "true"],
                    availableActions: [.download],
                    payload: ["directURL": base.appendingPathComponent("slow-range").absoluteString]
                )
            }

            let historyURL = testRoot.appendingPathComponent("cloud-pause-history.json")
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                aria2Engine: aria2Engine,
                cloudPublicEngine: cloudEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            // 3a. Pause while aria2 is transferring.
            let cloudDest = testRoot.appendingPathComponent("cloud-slow.bin")
            let cloudID = manager.enqueue([
                DownloadRequest(
                    accountID: "cloud",
                    remoteName: "",
                    providerID: .googleDrive,
                    engineID: .cloudPublic,
                    resourceType: .file,
                    sourcePath: "https://drive.google.com/file/d/test10b/view",
                    name: "cloud-slow.bin",
                    isDirectory: false,
                    expectedSize: server.payloadSize,
                    destinationURL: cloudDest,
                    allowOverwrite: false,
                    metadata: ["acceptRanges": "true"]
                )
            ])[0]

            let cloudStateURL = URL(fileURLWithPath: cloudDest.path + ".aria2")
            let cloudDownloading = await waitUntil(timeout: 20) {
                manager.jobs.first { $0.id == cloudID }?.status == .downloading
                    && fileSize(cloudDest) > 100_000
                    && FileManager.default.fileExists(atPath: cloudStateURL.path)
            }
            check(cloudDownloading, "cloudPublic: скачивание началось с частичным состоянием")

            await manager.pause(jobID: cloudID)
            check(manager.jobs.first { $0.id == cloudID }?.status == .paused, "cloudPublic: переход в .paused")
            check(FileManager.default.fileExists(atPath: cloudStateURL.path), "cloudPublic: .aria2 сохранён после паузы")
            check(
                (try? cloudStateURL.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true,
                "cloudPublic: .aria2 скрыт в Finder (UF_HIDDEN)"
            )

            manager.resume(jobID: cloudID)
            let cloudDone = await waitUntil(timeout: 60) {
                manager.jobs.first { $0.id == cloudID }?.status.isTerminal == true
            }
            check(
                cloudDone && manager.jobs.first { $0.id == cloudID }?.status == .completed,
                "cloudPublic: возобновление завершает загрузку"
            )
            check(resolveCounter.get() == 2, "cloudPublic: resolve вызван повторно при возобновлении")
            check(sha256(cloudDest) == server.payloadSHA256, "cloudPublic: SHA-256 совпадает после возобновления")

            // 3b. Pause during resolve (before aria2 starts), then resume cleanly.
            shouldHoldResolve.set(true)
            let preDest = testRoot.appendingPathComponent("cloud-preresolve.bin")
            let preID = manager.enqueue([
                DownloadRequest(
                    accountID: "cloud",
                    remoteName: "",
                    providerID: .googleDrive,
                    engineID: .cloudPublic,
                    resourceType: .file,
                    sourcePath: "https://drive.google.com/file/d/test10b-pre/view",
                    name: "cloud-preresolve.bin",
                    isDirectory: false,
                    expectedSize: server.payloadSize,
                    destinationURL: preDest,
                    allowOverwrite: false,
                    metadata: ["acceptRanges": "true"]
                )
            ])[0]

            let enteredResolve = await waitUntil(timeout: 5) { resolveCounter.get() >= 3 }
            check(enteredResolve, "cloudPublic: задание вошло в фазу resolve")
            let pauseTask = Task { @MainActor in
                await manager.pause(jobID: preID)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            shouldHoldResolve.set(false)
            await resolveGate.open()
            await pauseTask.value

            check(manager.jobs.first { $0.id == preID }?.status == .paused, "cloudPublic: пауза во время resolve переводит в .paused")
            manager.resume(jobID: preID)
            let preDone = await waitUntil(timeout: 60) {
                manager.jobs.first { $0.id == preID }?.status.isTerminal == true
            }
            check(
                preDone && manager.jobs.first { $0.id == preID }?.status == .completed,
                "cloudPublic: возобновление после паузы на resolve успешно завершается (нет залипания флага паузы)"
            )
            check(sha256(preDest) == server.payloadSHA256, "cloudPublic: файл после паузы на resolve корректен по SHA-256")
        }

        // MARK: - 4. Pause + Resume for .publicHTTP (PublicDownloadEngineAdapter)

        print("— Пауза и возобновление .publicHTTP (PublicDownloadEngineAdapter)")
        do {
            let fullPayload = Data((0..<4096).map { UInt8($0 % 251) })
            let fullSHA = SHA256.hash(data: fullPayload).map { String(format: "%02x", $0) }.joined()
            let halfPayload = Data(fullPayload.prefix(2048))

            let dest = testRoot.appendingPathComponent("public-file.bin")
            let partial = testRoot.appendingPathComponent(".public-file.bin.downdone-part")
            let cancelDest = testRoot.appendingPathComponent("public-cancel.bin")

            let api = ControlledPublicAPI(
                partialURL: partial,
                firstHalf: halfPayload
            )
            let publicEngine = PublicDownloadEngine(api: api)
            let historyURL = testRoot.appendingPathComponent("public-pause-history.json")
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                publicEngine: publicEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let publicID = manager.enqueue([
                DownloadRequest(
                    accountID: "public",
                    remoteName: "",
                    publicKey: "https://disk.yandex.ru/d/mock10b",
                    providerID: .yandexDisk,
                    engineID: .publicHTTP,
                    resourceType: .file,
                    sourcePath: "/public-file.bin",
                    name: "public-file.bin",
                    isDirectory: false,
                    expectedSize: Int64(fullPayload.count),
                    destinationURL: dest,
                    allowOverwrite: false
                )
            ])[0]

            let publicStarted = await waitUntil(timeout: 5) {
                api.callCount() >= 1 && FileManager.default.fileExists(atPath: partial.path)
            }
            check(publicStarted, "publicHTTP: загрузка стартовала и создала partial .downdone-part")
            if let job = manager.jobs.first(where: { $0.id == publicID }) {
                check(manager.canPause(job), "publicHTTP: активное задание можно поставить на паузу")
            }

            await manager.pause(jobID: publicID)
            check(manager.jobs.first { $0.id == publicID }?.status == .paused, "publicHTTP: статус после паузы → .paused")
            check(FileManager.default.fileExists(atPath: partial.path), "publicHTTP: partial .downdone-part сохранён после паузы")
            check(fileSize(partial) == Int64(halfPayload.count), "publicHTTP: размер partial не потерян")
            check(!FileManager.default.fileExists(atPath: dest.path), "publicHTTP: итоговый файл ещё не создан")

            // Complete the remaining half on disk to simulate Range continuation,
            // verifying resume picks up the preserved partial file and finalizes it.
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
            try handle.write(contentsOf: fullPayload.suffix(from: halfPayload.count))
            try handle.close()

            manager.resume(jobID: publicID)
            check(
                manager.jobs.first { $0.id == publicID }?.metadata["torrentResume"] == nil,
                "publicHTTP: resume не выставляет torrentResume"
            )
            let publicDone = await waitUntil(timeout: 10) {
                manager.jobs.first { $0.id == publicID }?.status.isTerminal == true
            }
            check(
                publicDone && manager.jobs.first { $0.id == publicID }?.status == .completed,
                "publicHTTP: возобновление завершает файл из сохранённого partial"
            )
            check(sha256(dest) == fullSHA, "publicHTTP: SHA-256 итогового файла совпадает")
            check(!FileManager.default.fileExists(atPath: partial.path), "publicHTTP: partial удалён после финализации")

            // Cancel (not pause) on publicHTTP must produce .cancelled.
            let cancelAPI = ControlledPublicAPI(
                partialURL: testRoot.appendingPathComponent(".public-cancel.bin.downdone-part"),
                firstHalf: halfPayload
            )
            let cancelManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: testRoot.appendingPathComponent("public-cancel-history.json")),
                publicEngine: PublicDownloadEngine(api: cancelAPI),
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let cancelID = cancelManager.enqueue([
                DownloadRequest(
                    accountID: "public",
                    remoteName: "",
                    publicKey: "https://disk.yandex.ru/d/mock10b",
                    providerID: .yandexDisk,
                    engineID: .publicHTTP,
                    resourceType: .file,
                    sourcePath: "/public-cancel.bin",
                    name: "public-cancel.bin",
                    isDirectory: false,
                    expectedSize: Int64(fullPayload.count),
                    destinationURL: cancelDest,
                    allowOverwrite: false
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { cancelAPI.callCount() >= 1 }
            await cancelManager.cancel(jobID: cancelID)
            check(
                cancelManager.jobs.first { $0.id == cancelID }?.status == .cancelled,
                "publicHTTP: отмена (не пауза) переводит задание в .cancelled"
            )
        } catch {
            check(false, "publicHTTP тест упал с ошибкой: \(error.localizedDescription)")
        }

        // MARK: - 5. Pause + Resume + Post-processing guard for .ytdlp

        print("— Пауза, возобновление и защита постобработки .ytdlp")
        do {
            let fakeBinDir = testRoot.appendingPathComponent("fake-media-bin", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
            let mediaWorkRoot = testRoot.appendingPathComponent("media-work", isDirectory: true)
            try FileManager.default.createDirectory(at: mediaWorkRoot, withIntermediateDirectories: true)

            let mergeEnteredMarker = testRoot.appendingPathComponent("ytdlp-merge-entered")
            let mergeReleaseMarker = testRoot.appendingPathComponent("ytdlp-merge-release")
            let continueSeenMarker = testRoot.appendingPathComponent("ytdlp-continue-seen")
            let partPreservedMarker = testRoot.appendingPathComponent("ytdlp-part-preserved")

            let fakeYTDLP = fakeBinDir.appendingPathComponent("yt-dlp")
            let fakeFFmpeg = fakeBinDir.appendingPathComponent("ffmpeg")
            let fakeFFprobe = fakeBinDir.appendingPathComponent("ffprobe")

            let ytdlpScript = """
            #!/bin/sh
            OUT_DIR=""
            HAS_CONTINUE=0
            NEXT_IS_PATHS=0
            for arg in "$@"; do
              if [ "$NEXT_IS_PATHS" = "1" ]; then
                OUT_DIR="$arg"
                NEXT_IS_PATHS=0
                continue
              fi
              case "$arg" in
                --continue) HAS_CONTINUE=1 ;;
                --paths) NEXT_IS_PATHS=1 ;;
              esac
            done
            PART_FILE="$OUT_DIR/video.mp4.part"
            FINAL_FILE="$OUT_DIR/video.mp4"
            if [ ! -f "$PART_FILE" ]; then
              printf 'partial-video-bytes' > "$PART_FILE"
              printf 'DD_PROGRESS {"status":"downloading","filename":"%s","downloaded_bytes":500,"total_bytes":1000,"speed":100,"eta":5}\\n' "$FINAL_FILE"
              sleep 30
              exit 0
            else
              if [ "$HAS_CONTINUE" = "1" ]; then
                touch "\(continueSeenMarker.path)"
              fi
              touch "\(partPreservedMarker.path)"
              printf 'DD_PROGRESS {"status":"downloading","filename":"%s","downloaded_bytes":800,"total_bytes":1000,"speed":100,"eta":2}\\n' "$FINAL_FILE"
              sleep 0.1
              printf 'DD_PP {"postprocessor":"Merger"}\\n'
              touch "\(mergeEnteredMarker.path)"
              i=0
              while [ ! -f "\(mergeReleaseMarker.path)" ] && [ "$i" -lt 100 ]; do
                sleep 0.05
                i=$((i + 1))
              done
              printf 'final-mp4-content-bytes' > "$FINAL_FILE"
              rm -f "$PART_FILE"
              printf 'DD_FILE {"filepath":"%s","title":"Test","ext":"mp4"}\\n' "$FINAL_FILE"
              exit 0
            fi
            """
            try Data(ytdlpScript.utf8).write(to: fakeYTDLP)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeYTDLP.path)

            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeFFmpeg)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeFFmpeg.path)

            let ffprobeScript = """
            #!/bin/sh
            printf '{"streams":[{"codec_type":"video","codec_name":"h264","width":1280,"height":720},{"codec_type":"audio","codec_name":"aac"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"10.0"}}\\n'
            """
            try Data(ffprobeScript.utf8).write(to: fakeFFprobe)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeFFprobe.path)

            let testURL = URL(string: "https://www.youtube.com/watch?v=stage10btest")!
            let canResolveYouTube: Bool
            do {
                try await MediaURLPolicy.validate(testURL)
                canResolveYouTube = true
            } catch {
                canResolveYouTube = false
            }

            if canResolveYouTube {
                let cache = MediaMetadataCache()
                let fakeMetadata = MediaMetadata(
                    platform: .youtube,
                    title: "Stage 10B Test Video",
                    author: "DownDone",
                    duration: 10,
                    thumbnailURL: nil,
                    webpageURL: testURL,
                    extractorKey: "Youtube",
                    formats: [
                        MediaFormat(
                            formatID: "136",
                            ext: "mp4",
                            width: 1280,
                            height: 720,
                            fps: 30,
                            videoCodec: "h264",
                            audioCodec: nil,
                            totalBitrate: 1500,
                            audioBitrate: nil,
                            fileSize: 1000,
                            fileSizeApprox: nil,
                            formatNote: "720p",
                            language: nil,
                            hasDRM: false
                        ),
                        MediaFormat(
                            formatID: "140",
                            ext: "m4a",
                            width: nil,
                            height: nil,
                            fps: nil,
                            videoCodec: nil,
                            audioCodec: "aac",
                            totalBitrate: 128,
                            audioBitrate: 128,
                            fileSize: 200,
                            fileSizeApprox: nil,
                            formatNote: "medium",
                            language: nil,
                            hasDRM: false
                        )
                    ]
                )
                let options = MediaDownloadOptions(
                    mode: .video,
                    videoQualityHeight: 720,
                    container: .mp4,
                    audioFormat: .original,
                    mp3Bitrate: 192
                )
                let tools = MediaToolPaths(
                    ytDlp: fakeYTDLP,
                    ffmpeg: fakeFFmpeg,
                    ffprobe: fakeFFprobe,
                    quickJS: nil
                )
                let cookieProvider = EmptyMediaCookies()
                let ytdlpService = YTDLPService(
                    toolsProvider: StaticMediaTools(paths: tools),
                    cookieProvider: cookieProvider
                )
                cache.store(
                    fakeMetadata,
                    url: testURL,
                    platform: .youtube,
                    authContext: ytdlpService.metadataCacheContext(for: .youtube)
                )

                let ytdlpEngine = YTDLPDownloadEngine(
                    service: ytdlpService,
                    cookieProvider: cookieProvider,
                    workingRootProvider: { mediaWorkRoot },
                    cache: cache
                )
                let historyURL = testRoot.appendingPathComponent("ytdlp-pause-history.json")
                let manager = DownloadManager(
                    maxConcurrentDownloads: 1,
                    historyStore: DownloadHistoryStore(fileURL: historyURL),
                    ytdlpEngine: ytdlpEngine,
                    serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
                )

                let mediaDest = testRoot.appendingPathComponent("Stage 10B Test Video.mp4")
                let ytdlpID = manager.enqueue([
                    DownloadRequest(
                        accountID: "media",
                        remoteName: "",
                        providerID: .media,
                        engineID: .ytdlp,
                        resourceType: .file,
                        sourcePath: testURL.absoluteString,
                        name: "Stage 10B Test Video.mp4",
                        isDirectory: false,
                        expectedSize: 1200,
                        destinationURL: mediaDest,
                        allowOverwrite: false,
                        metadata: YTDLPDownloadEngine.metadataDictionary(options: options)
                    )
                ])[0]

                let workKey = MediaFileFinalizer.uniqueDirectoryKey(url: testURL, options: options)
                let expectedPart = mediaWorkRoot
                    .appendingPathComponent(workKey, isDirectory: true)
                    .appendingPathComponent("video.mp4.part")

                let enteredDownload = await waitUntil(timeout: 15) {
                    let job = manager.jobs.first { $0.id == ytdlpID }
                    return job?.status == .downloading
                        && FileManager.default.fileExists(atPath: expectedPart.path)
                }
                check(enteredDownload, "ytdlp: скачивание началось и создало .part в детерминированной папке")
                if let job = manager.jobs.first(where: { $0.id == ytdlpID }) {
                    check(manager.canPause(job), "ytdlp: во время скачивания canPause == true")
                }

                await manager.pause(jobID: ytdlpID)
                check(manager.jobs.first { $0.id == ytdlpID }?.status == .paused, "ytdlp: переход в .paused")
                check(FileManager.default.fileExists(atPath: expectedPart.path), "ytdlp: .part сохранён после паузы")

                // Resume and test post-processing (.merging) pause guard.
                manager.resume(jobID: ytdlpID)
                check(
                    manager.jobs.first { $0.id == ytdlpID }?.metadata["torrentResume"] == nil,
                    "ytdlp: resume не выставляет torrentResume"
                )

                let enteredMerging = await waitUntil(timeout: 15) {
                    FileManager.default.fileExists(atPath: mergeEnteredMarker.path)
                        && manager.jobs.first { $0.id == ytdlpID }?.stage == .merging
                }
                check(enteredMerging, "ytdlp: возобновление дошло до этапа .merging")
                if let mergingJob = manager.jobs.first(where: { $0.id == ytdlpID }) {
                    check(!manager.canPause(mergingJob), "ytdlp: на этапе .merging canPause == false")
                }

                // Engine-level guard: calling pause directly during .merging must be ignored.
                await ytdlpEngine.pause(jobID: ytdlpID)
                try? Data().write(to: mergeReleaseMarker)

                let ytdlpCompleted = await waitUntil(timeout: 15) {
                    manager.jobs.first { $0.id == ytdlpID }?.status.isTerminal == true
                }
                check(
                    ytdlpCompleted && manager.jobs.first { $0.id == ytdlpID }?.status == .completed,
                    "ytdlp: пауза во время .merging проигнорирована, загрузка завершилась .completed"
                )
                check(FileManager.default.fileExists(atPath: continueSeenMarker.path), "ytdlp: передан флаг --continue при возобновлении")
                check(FileManager.default.fileExists(atPath: partPreservedMarker.path), "ytdlp: повторный запуск увидел сохранённый .part")
                check(FileManager.default.fileExists(atPath: mediaDest.path), "ytdlp: итоговый медиафайл перенесён в папку назначения")
            } else {
                // Offline fallback: verify DownloadManager + PausableDownloadEngine stage guard.
                let controlled = ControlledMediaEngine()
                let historyURL = testRoot.appendingPathComponent("ytdlp-offline-history.json")
                let manager = DownloadManager(
                    maxConcurrentDownloads: 1,
                    historyStore: DownloadHistoryStore(fileURL: historyURL),
                    ytdlpEngine: controlled,
                    serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
                )
                let id = manager.enqueue([
                    DownloadRequest(
                        accountID: "media",
                        remoteName: "",
                        providerID: .media,
                        engineID: .ytdlp,
                        resourceType: .file,
                        sourcePath: testURL.absoluteString,
                        name: "offline-video.mp4",
                        isDirectory: false,
                        expectedSize: 1000,
                        destinationURL: testRoot.appendingPathComponent("offline-video.mp4"),
                        allowOverwrite: false
                    )
                ])[0]
                _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == id }?.stage == .downloading }
                check(manager.canPause(manager.jobs.first { $0.id == id }!), "ytdlp (offline): canPause == true на downloading")
                await manager.pause(jobID: id)
                check(manager.jobs.first { $0.id == id }?.status == .paused, "ytdlp (offline): пауза переводит в .paused")
                manager.resume(jobID: id)
                _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == id }?.stage == .merging }
                check(!manager.canPause(manager.jobs.first { $0.id == id }!), "ytdlp (offline): canPause == false на merging")
                await manager.pause(jobID: id)
                controlled.releaseMerge()
                let done = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == id }?.status == .completed }
                check(done, "ytdlp (offline): пауза на merging игнорируется и загрузка завершается")
            }
        } catch {
            check(false, "ytdlp тест упал с ошибкой: \(error.localizedDescription)")
        }

        // MARK: - 6. removeJob(jobID:) and clearAttentionJobs()

        print("— removeJob(jobID:) и clearAttentionJobs() без удаления файлов")
        do {
            let historyURL = testRoot.appendingPathComponent("remove-history.json")
            let controllable = ControlledPausableEngine()
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                aria2Engine: controllable,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            // Create real files on disk to prove removeJob / clearAttentionJobs NEVER delete them.
            let activeFile = testRoot.appendingPathComponent("keep-active.bin")
            let queuedFile = testRoot.appendingPathComponent("keep-queued.bin")
            let pausedFile = testRoot.appendingPathComponent("keep-paused.bin")
            let cancelledFile = testRoot.appendingPathComponent("keep-cancelled.bin")
            let failedFile = testRoot.appendingPathComponent("keep-failed.bin")
            let completedFile = testRoot.appendingPathComponent("keep-completed.bin")
            for file in [activeFile, queuedFile, pausedFile, cancelledFile, failedFile, completedFile] {
                try Data("important-data".utf8).write(to: file)
            }

            func makeReq(name: String, dest: URL, mode: String) -> DownloadRequest {
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/\(name)",
                    name: name,
                    isDirectory: false,
                    expectedSize: 14,
                    destinationURL: dest,
                    allowOverwrite: true,
                    metadata: ["mode": mode, "acceptRanges": "true"]
                )
            }

            // 1) Completed job
            let completedID = manager.enqueue([makeReq(name: "completed.bin", dest: completedFile, mode: "complete")])[0]
            _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == completedID }?.status == .completed }

            // 2) Failed job
            let failedID = manager.enqueue([makeReq(name: "failed.bin", dest: failedFile, mode: "fail")])[0]
            _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == failedID }?.status == .failed }

            // 3) Paused job
            let pausedID = manager.enqueue([makeReq(name: "paused.bin", dest: pausedFile, mode: "hold")])[0]
            _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == pausedID }?.status == .downloading }
            await manager.pause(jobID: pausedID)

            // 4) Cancelled job
            let cancelledID = manager.enqueue([makeReq(name: "cancelled.bin", dest: cancelledFile, mode: "hold")])[0]
            _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == cancelledID }?.status == .downloading }
            await manager.cancel(jobID: cancelledID)

            // 5) Active + queued jobs
            let activeID = manager.enqueue([makeReq(name: "active.bin", dest: activeFile, mode: "hold")])[0]
            let queuedID = manager.enqueue([makeReq(name: "queued.bin", dest: queuedFile, mode: "hold")])[0]
            _ = await waitUntil(timeout: 5) { manager.jobs.first { $0.id == activeID }?.status == .downloading }

            // Refuses non-terminal & unknown IDs
            check(!manager.removeJob(jobID: activeID), "removeJob: отказывается удалять активное задание")
            check(!manager.removeJob(jobID: queuedID), "removeJob: отказывается удалять задание в очереди")
            check(!manager.removeJob(jobID: pausedID), "removeJob: отказывается удалять приостановленное задание")
            check(!manager.removeJob(jobID: UUID()), "removeJob: возвращает false для неизвестного ID")

            // Removes terminal cancelled job, keeps file on disk, persists across reload
            check(manager.removeJob(jobID: cancelledID), "removeJob: удаляет отменённое задание")
            check(!manager.jobs.contains { $0.id == cancelledID }, "removeJob: отменённое задание исчезло из списка")
            check(FileManager.default.fileExists(atPath: cancelledFile.path), "removeJob: файл на диске НЕ удалён")

            let reloadedAfterRemove = DownloadHistoryStore(fileURL: historyURL).load()
            check(!reloadedAfterRemove.contains { $0.id == cancelledID }, "removeJob: удаление сохранено на диск")
            check(reloadedAfterRemove.contains { $0.id == failedID }, "removeJob: остальные записи остались на месте")

            // Add another cancelled job, then test clearAttentionJobs()
            let cancelledID2 = manager.enqueue([makeReq(name: "cancelled2.bin", dest: cancelledFile, mode: "hold")])[0]
            await manager.cancel(jobID: cancelledID2)
            check(manager.attentionJobs.count == 2, "attentionJobs содержит и failed, и cancelled")

            manager.clearAttentionJobs()
            check(manager.attentionJobs.isEmpty, "clearAttentionJobs: список attentionJobs пуст")
            check(manager.jobs.contains { $0.id == completedID }, "clearAttentionJobs: завершённое задание сохранено")
            check(manager.jobs.contains { $0.id == pausedID }, "clearAttentionJobs: приостановленное задание сохранено")
            check(manager.jobs.contains { $0.id == activeID }, "clearAttentionJobs: активное задание сохранено")
            check(manager.jobs.contains { $0.id == queuedID }, "clearAttentionJobs: ожидающее задание сохранено")
            check(
                [activeFile, queuedFile, pausedFile, cancelledFile, failedFile, completedFile]
                    .allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                "clearAttentionJobs: ни один файл на диске не удалён"
            )

            let reloadedAfterClear = DownloadHistoryStore(fileURL: historyURL).load()
            check(
                !reloadedAfterClear.contains { $0.status == .failed || $0.status == .cancelled },
                "clearAttentionJobs: очистка сохранена в истории на диске"
            )
            check(
                reloadedAfterClear.contains { $0.id == completedID }
                    && reloadedAfterClear.contains { $0.id == pausedID },
                "clearAttentionJobs: completed и paused сохранены в истории на диске"
            )

            // Clean up active/queued tasks
            await manager.cancel(jobID: queuedID)
            await manager.cancel(jobID: activeID)
        } catch {
            check(false, "removeJob/clearAttentionJobs тест упал с ошибкой: \(error.localizedDescription)")
        }

        // MARK: - 7. Pause-then-Cancel race & CloudPublic in-flight resolve cancellation

        print("— Гонка Pause → Cancel и немедленная отмена resolve в CloudPublic")
        do {
            // 7a. Pause-then-Cancel race (DownloadEngineError.pausedByUser)
            let raceEngine = DelayedPauseEngine(kind: .aria2, throwTorrentError: false)
            let raceManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: testRoot.appendingPathComponent("race-history.json")),
                aria2Engine: raceEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let raceID = raceManager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/race.bin",
                    name: "race.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("race.bin"),
                    allowOverwrite: true,
                    metadata: ["acceptRanges": "true"]
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { raceManager.jobs.first { $0.id == raceID }?.status == .downloading }

            let pauseTask = Task { @MainActor in
                await raceManager.pause(jobID: raceID)
            }
            let pauseEntered = await waitUntil(timeout: 5) { raceEngine.didReceivePause }
            check(pauseEntered, "race: движок получил pause")
            let cancelTask = Task { @MainActor in
                await raceManager.cancel(jobID: raceID)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            raceEngine.releasePause()
            await pauseTask.value
            await cancelTask.value
            check(
                raceManager.jobs.first { $0.id == raceID }?.status == .cancelled,
                "race (DownloadEngineError.pausedByUser): отмена после паузы завершает задание как .cancelled, не .paused"
            )

            // 7b. Pause-then-Cancel race (TorrentEngineError.pausedByUser)
            let torrentRaceEngine = DelayedPauseEngine(kind: .torrent, throwTorrentError: true)
            let torrentRaceManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: testRoot.appendingPathComponent("torrent-race-history.json")),
                torrentEngine: torrentRaceEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let torrentRaceID = torrentRaceManager.enqueue([
                DownloadRequest(
                    accountID: "torrent",
                    remoteName: "",
                    providerID: .torrent,
                    engineID: .torrent,
                    resourceType: .torrent,
                    sourcePath: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
                    name: "race.torrent",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("race-torrent.bin"),
                    allowOverwrite: true
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { torrentRaceManager.jobs.first { $0.id == torrentRaceID }?.status == .downloading }

            let tPauseTask = Task { @MainActor in
                await torrentRaceManager.pause(jobID: torrentRaceID)
            }
            _ = await waitUntil(timeout: 5) { torrentRaceEngine.didReceivePause }
            let tCancelTask = Task { @MainActor in
                await torrentRaceManager.cancel(jobID: torrentRaceID)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            torrentRaceEngine.releasePause()
            await tPauseTask.value
            await tCancelTask.value
            check(
                torrentRaceManager.jobs.first { $0.id == torrentRaceID }?.status == .cancelled,
                "race (TorrentEngineError.pausedByUser): отмена после паузы завершает задание как .cancelled, не .paused"
            )

            // 7c. CloudPublicDownloadEngine cancels in-flight resolve immediately on pause()
            let resolveStarted = FlagBox()
            let resolveCancelled = FlagBox()
            let cloudCancelResolveEngine = CloudPublicDownloadEngine(aria2: aria2Engine) { _ in
                resolveStarted.set(true)
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch is CancellationError {
                    resolveCancelled.set(true)
                    throw CancellationError()
                }
                throw CloudPublicEngineError.directUnavailable
            }
            let cloudResolveManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: testRoot.appendingPathComponent("cloud-resolve-cancel-history.json")),
                aria2Engine: aria2Engine,
                cloudPublicEngine: cloudCancelResolveEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let crID = cloudResolveManager.enqueue([
                DownloadRequest(
                    accountID: "cloud",
                    remoteName: "",
                    providerID: .googleDrive,
                    engineID: .cloudPublic,
                    resourceType: .file,
                    sourcePath: "https://drive.google.com/file/d/inflight10b/view",
                    name: "inflight.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("inflight.bin"),
                    allowOverwrite: false,
                    metadata: ["acceptRanges": "true"]
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { resolveStarted.get() }
            await cloudResolveManager.pause(jobID: crID)
            check(resolveCancelled.get(), "cloudPublic: pause немедленно отменяет активный resolve")
            check(
                cloudResolveManager.jobs.first { $0.id == crID }?.status == .paused,
                "cloudPublic: отмена resolve через pause переводит задание в .paused"
            )
        }

        // MARK: - 8. Deduplication: pause-resume-pause & cancel-retry-cancel

        print("— Дедупликация карточек: pause→resume→pause→resume→complete и cancel→retry→cancel")
        do {
            let dedupEngine = MultiStepPauseEngine()
            let dedupHistory = testRoot.appendingPathComponent("dedup-history.json")
            let dedupManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: dedupHistory),
                aria2Engine: dedupEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let repeatDest = testRoot.appendingPathComponent("repeat-pause.bin")
            let repeatReq = DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/repeat-pause.bin",
                name: "repeat-pause.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: repeatDest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true"]
            )

            // 8a. pause -> resume -> pause -> enqueue(same) -> complete = строго 1 job
            let jobID = dedupManager.enqueue([repeatReq])[0]
            _ = await waitUntil(timeout: 5) {
                dedupManager.jobs.first { $0.id == jobID }?.status == .downloading
                    && (dedupManager.jobs.first { $0.id == jobID }?.bytesDownloaded ?? 0) >= 300
            }

            await dedupManager.pause(jobID: jobID)
            check(dedupManager.jobs.count == 1, "dedup: после 1-й паузы строго 1 задание в manager.jobs")
            check(dedupManager.jobs[0].status == .paused, "dedup: статус после 1-й паузы == .paused")
            check(dedupManager.jobs[0].bytesDownloaded >= 300, "dedup: прогресс сохранён после 1-й паузы")

            dedupManager.resume(jobID: jobID)
            // Сразу после resume -> launchJob bytesDownloaded не обнуляется в 0
            check(
                (dedupManager.jobs.first { $0.id == jobID }?.bytesDownloaded ?? 0) >= 300,
                "dedup: launchJob после resume сохраняет bytesDownloaded > 0"
            )
            _ = await waitUntil(timeout: 5) {
                dedupManager.jobs.first { $0.id == jobID }?.status == .downloading
                    && dedupEngine.attemptCount(for: jobID) >= 2
            }

            await dedupManager.pause(jobID: jobID)
            check(dedupManager.jobs.count == 1, "dedup: после 2-й паузы (pause→resume→pause) строго 1 задание")
            check(dedupManager.jobs[0].id == jobID, "dedup: UUID задания не изменился")
            check(dedupManager.jobs[0].status == .paused, "dedup: статус после 2-й паузы == .paused")

            // Повторный enqueue того же paused (destinationURL, sourcePath) возобновляет существующее задание, не создаёт дубликат
            let reEnqueuedID = dedupManager.enqueue([repeatReq])[0]
            check(reEnqueuedID == jobID, "dedup: enqueue того же .paused файла возвращает существующий UUID")
            check(dedupManager.jobs.count == 1, "dedup: enqueue того же .paused файла не создаёт дубликат")

            let finishedRepeat = await waitUntil(timeout: 5) {
                dedupManager.jobs.first { $0.id == jobID }?.status == .completed
            }
            check(finishedRepeat, "dedup: pause→resume→pause→resume→complete успешно завершилось")
            check(dedupManager.jobs.count == 1, "dedup: итог после многократных пауз — строго 1 задание в manager.jobs")

            // 8b. cancel -> retry -> active/paused/cancel -> retry -> complete: attentionJobs без дубликатов
            let retryDest = testRoot.appendingPathComponent("retry-dedup.bin")
            let retryReq = DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/retry-dedup.bin",
                name: "retry-dedup.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: retryDest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true", "holdForever": "true"]
            )

            let firstAttempt = dedupManager.enqueue([retryReq])[0]
            _ = await waitUntil(timeout: 5) {
                dedupManager.jobs.first { $0.id == firstAttempt }?.status == .downloading
            }
            await dedupManager.cancel(jobID: firstAttempt)
            check(dedupManager.attentionJobs.count == 1, "dedup attention: после 1-й отмены ровно 1 карточка")
            check(dedupManager.attentionJobs[0].id == firstAttempt, "dedup attention: показана 1-я отменённая попытка")

            // Retry: reuses the SAME UUID in-place, so no duplicate card is left behind
            let secondAttempt = dedupManager.retry(jobID: firstAttempt)
            check(secondAttempt == firstAttempt, "dedup attention: retry reuses the same UUID in place")
            check(
                dedupManager.jobs.filter { $0.destinationURL == retryDest }.count == 1,
                "dedup attention: in-place retry keeps strictly 1 job without duplicates"
            )
            if let secondAttempt {
                _ = await waitUntil(timeout: 5) {
                    dedupManager.jobs.first { $0.id == secondAttempt }?.status == .downloading
                }
                check(
                    dedupManager.attentionJobs.isEmpty,
                    "dedup attention: пока retry активен, устаревшая отменённая карточка скрыта"
                )

                // Пауза 2-й попытки — старая отменённая всё равно скрыта
                await dedupManager.pause(jobID: secondAttempt)
                check(
                    dedupManager.attentionJobs.isEmpty,
                    "dedup attention: пока retry на паузе, устаревшая отменённая карточка скрыта"
                )

                // Отмена 2-й попытки: в attentionJobs строго 1 карточка (только 2-я, не 2 дубликата!)
                await dedupManager.cancel(jobID: secondAttempt)
                check(
                    dedupManager.attentionJobs.count == 1,
                    "dedup attention: после cancel→retry→cancel в attentionJobs строго 1 карточка (не 2)"
                )
                check(
                    dedupManager.attentionJobs.first?.id == secondAttempt,
                    "dedup attention: в attentionJobs остаётся только последняя отменённая попытка"
                )

                // 3-я попытка завершается — все старые отменённые скрыты из attentionJobs
                dedupEngine.completeOnNextRun(forPath: retryDest.standardizedFileURL.path)
                let thirdAttempt = dedupManager.retry(jobID: secondAttempt)
                check(thirdAttempt == firstAttempt, "dedup attention: 3rd attempt reuses the same UUID")
                let thirdDone = await waitUntil(timeout: 5) {
                    guard let thirdAttempt else { return false }
                    return dedupManager.jobs.first { $0.id == thirdAttempt }?.status == .completed
                }
                check(thirdDone, "dedup attention: 3-я попытка успешно завершилась")
                check(
                    dedupManager.attentionJobs.isEmpty,
                    "dedup attention: после успешного завершения все старые отменённые скрыты из attentionJobs"
                )
            }

            // 8c. L3: одиночный removeJob после cancel->retry->cancel очищает attentionJobs
            // без «воскрешения» старой отменённой карточки
            let l3Dest = testRoot.appendingPathComponent("l3-single-delete.bin")
            let l3Req = DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/l3-single-delete.bin",
                name: "l3-single-delete.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: l3Dest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true", "holdForever": "true"]
            )
            let l3First = dedupManager.enqueue([l3Req])[0]
            _ = await waitUntil(timeout: 5) { dedupManager.jobs.first { $0.id == l3First }?.status == .downloading }
            await dedupManager.cancel(jobID: l3First)
            let l3Second = dedupManager.retry(jobID: l3First)!
            check(l3Second == l3First, "L3: in-place retry keeps same UUID")
            _ = await waitUntil(timeout: 5) { dedupManager.jobs.first { $0.id == l3Second }?.status == .downloading }
            await dedupManager.cancel(jobID: l3Second)
            check(dedupManager.attentionJobs.count == 1 && dedupManager.attentionJobs[0].id == l3Second, "L3: перед removeJob в attentionJobs ровно 1 карточка")
            check(dedupManager.removeJob(jobID: l3Second), "L3: removeJob удаляет последнюю отменённую карточку")
            check(dedupManager.attentionJobs.isEmpty, "L3: одиночный removeJob полностью очищает attentionJobs (старая отменённая не воскресает)")

            // 8d. M5: enqueue НЕ схлопывает paused job при отличии publicKey или metadata (например, yt-dlp options)
            let m5Dest = testRoot.appendingPathComponent("m5-distinct.bin")
            let m5Req1 = DownloadRequest(
                accountID: "http",
                remoteName: "",
                publicKey: "pub-key-A",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/shared-url",
                name: "m5-distinct.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: m5Dest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true", "videoQuality": "720", "holdForever": "true"]
            )
            let m5ID1 = dedupManager.enqueue([m5Req1])[0]
            _ = await waitUntil(timeout: 5) { dedupManager.jobs.first { $0.id == m5ID1 }?.status == .downloading }
            await dedupManager.pause(jobID: m5ID1)
            check(dedupManager.jobs.first { $0.id == m5ID1 }?.status == .paused, "M5: базовое задание поставлено на паузу")

            // Distinct publicKey -> must NOT reuse paused job
            let m5ReqDiffKey = DownloadRequest(
                accountID: "http",
                remoteName: "",
                publicKey: "pub-key-B",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/shared-url",
                name: "m5-distinct.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: m5Dest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true", "videoQuality": "720", "holdForever": "true"]
            )
            let m5ID2 = dedupManager.enqueue([m5ReqDiffKey])[0]
            check(m5ID2 != m5ID1, "M5: enqueue с другим publicKey НЕ переиспользует .paused задание")
            await dedupManager.cancel(jobID: m5ID2)

            // Distinct yt-dlp/metadata options -> must NOT reuse paused job
            let m5ReqDiffMeta = DownloadRequest(
                accountID: "http",
                remoteName: "",
                publicKey: "pub-key-A",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/shared-url",
                name: "m5-distinct.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: m5Dest,
                allowOverwrite: false,
                metadata: ["acceptRanges": "true", "videoQuality": "1080", "holdForever": "true"]
            )
            let m5ID3 = dedupManager.enqueue([m5ReqDiffMeta])[0]
            check(m5ID3 != m5ID1, "M5: enqueue с другими параметрами metadata (videoQuality) НЕ переиспользует .paused задание")
            await dedupManager.cancel(jobID: m5ID3)
            await dedupManager.cancel(jobID: m5ID1)
        }

        // MARK: - 9. rclone folder pause, browserStaticDirectURL, protectedTorrentJobIDs & cleanupRemovedJob

        print("— rclone folder pause, browserStaticDirectURL, protectedTorrentJobIDs и cleanupRemovedJob")
        do {
            let rcloneMock = MockPausableRcloneEngine()
            let cleanupMock = CleanupTrackingEngine()
            let rcloneHistoryURL = testRoot.appendingPathComponent("rclone-folder-pause-history.json")
            let rcloneManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: rcloneHistoryURL),
                rcloneEngine: rcloneMock,
                ytdlpEngine: cleanupMock,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            var rcloneDirJob = DownloadJob(
                accountID: "yd",
                remoteName: "yd",
                providerID: .yandexDisk,
                engineID: .rclone,
                sourcePath: "/Folder",
                name: "Folder",
                isDirectory: true,
                destinationURL: testRoot.appendingPathComponent("Folder", isDirectory: true),
                expectedSize: nil,
                allowOverwrite: false
            )
            rcloneDirJob.status = .downloading
            check(
                rcloneManager.canPause(rcloneDirJob),
                "canPause: rclone directory job с PausableDownloadEngine → true"
            )

            var rcloneFileJob = DownloadJob(
                accountID: "yd",
                remoteName: "yd",
                providerID: .yandexDisk,
                engineID: .rclone,
                sourcePath: "/file.bin",
                name: "file.bin",
                isDirectory: false,
                destinationURL: testRoot.appendingPathComponent("rclone-file.bin"),
                expectedSize: 1024,
                allowOverwrite: false
            )
            rcloneFileJob.status = .downloading
            check(
                !rcloneManager.canPause(rcloneFileJob),
                "canPause: rclone single-file job → false"
            )

            var browserStaticJob = DownloadJob(
                accountID: "browser",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                sourcePath: "https://example.com/static.zip",
                name: "static.zip",
                isDirectory: false,
                destinationURL: testRoot.appendingPathComponent("static.zip"),
                expectedSize: 1024,
                allowOverwrite: false,
                metadata: [
                    "browserDownload": "true",
                    "browserStaticDirectURL": "true",
                    "acceptRanges": "true"
                ]
            )
            browserStaticJob.status = .downloading
            check(
                rcloneManager.canPause(browserStaticJob),
                "canPause: browserStaticDirectURL=true + acceptRanges=true → true"
            )

            browserStaticJob.metadata["acceptRanges"] = "false"
            check(
                !rcloneManager.canPause(browserStaticJob),
                "canPause: browserStaticDirectURL=true + acceptRanges=false → false"
            )

            // cleanupRemovedJob called on removeJob, clearAttentionJobs, clearHistory
            let ytID1 = rcloneManager.enqueue([
                DownloadRequest(
                    accountID: "media",
                    remoteName: "",
                    providerID: .media,
                    engineID: .ytdlp,
                    resourceType: .file,
                    sourcePath: "https://www.youtube.com/watch?v=cleanup1",
                    name: "cleanup1.mp4",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("cleanup1.mp4"),
                    allowOverwrite: false,
                    metadata: ["mode": "complete"]
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { rcloneManager.jobs.first { $0.id == ytID1 }?.status == .completed }
            check(rcloneManager.removeJob(jobID: ytID1), "cleanupRemovedJob: removeJob удаляет завершённое задание")
            check(cleanupMock.cleanedJobIDs == [ytID1], "cleanupRemovedJob: вызван при removeJob")

            let ytID2 = rcloneManager.enqueue([
                DownloadRequest(
                    accountID: "media",
                    remoteName: "",
                    providerID: .media,
                    engineID: .ytdlp,
                    resourceType: .file,
                    sourcePath: "https://www.youtube.com/watch?v=cleanup2",
                    name: "cleanup2.mp4",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("cleanup2.mp4"),
                    allowOverwrite: false,
                    metadata: ["mode": "fail"]
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { rcloneManager.jobs.first { $0.id == ytID2 }?.status == .failed }
            rcloneManager.clearAttentionJobs()
            check(cleanupMock.cleanedJobIDs == [ytID1, ytID2], "cleanupRemovedJob: вызван при clearAttentionJobs")

            let ytID3 = rcloneManager.enqueue([
                DownloadRequest(
                    accountID: "media",
                    remoteName: "",
                    providerID: .media,
                    engineID: .ytdlp,
                    resourceType: .file,
                    sourcePath: "https://www.youtube.com/watch?v=cleanup3",
                    name: "cleanup3.mp4",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("cleanup3.mp4"),
                    allowOverwrite: false,
                    metadata: ["mode": "complete"]
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { rcloneManager.jobs.first { $0.id == ytID3 }?.status == .completed }
            rcloneManager.clearHistory()
            check(cleanupMock.cleanedJobIDs == [ytID1, ytID2, ytID3], "cleanupRemovedJob: вызван при clearHistory")

            // protectedTorrentJobIDs must protect .interrupted and .failed (plus .paused/.downloading/.queued),
            // and exclude .completed and .cancelled.
            let protHistoryURL = testRoot.appendingPathComponent("protected-torrent-history.json")
            let protHistoryStore = DownloadHistoryStore(fileURL: protHistoryURL)

            func makePersistedTorrentJob(status: DownloadStatus, name: String) -> DownloadJob {
                var job = DownloadJob(
                    accountID: "torrent",
                    remoteName: "",
                    providerID: .torrent,
                    engineID: .torrent,
                    resourceType: .torrent,
                    sourcePath: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
                    name: name,
                    isDirectory: false,
                    destinationURL: testRoot.appendingPathComponent(name),
                    expectedSize: 100,
                    allowOverwrite: false
                )
                job.status = status
                return job
            }

            let interruptedTorrent = makePersistedTorrentJob(status: .downloading, name: "interrupted.bin")
            let failedTorrent = makePersistedTorrentJob(status: .failed, name: "failed.bin")
            let pausedTorrent = makePersistedTorrentJob(status: .paused, name: "paused.bin")
            let completedTorrent = makePersistedTorrentJob(status: .completed, name: "completed.bin")
            let cancelledTorrent = makePersistedTorrentJob(status: .cancelled, name: "cancelled.bin")
            try protHistoryStore.save([
                interruptedTorrent,
                failedTorrent,
                pausedTorrent,
                completedTorrent,
                cancelledTorrent
            ])

            let torrentHoldEngine = DelayedPauseEngine(kind: .torrent, throwTorrentError: true)
            let protManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: protHistoryStore,
                torrentEngine: torrentHoldEngine,
                maxConcurrentTorrentDownloads: 1,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let activeTorrentID = protManager.enqueue([
                DownloadRequest(
                    accountID: "torrent",
                    remoteName: "",
                    providerID: .torrent,
                    engineID: .torrent,
                    resourceType: .torrent,
                    sourcePath: "magnet:?xt=urn:btih:1123456789abcdef0123456789abcdef01234567",
                    name: "active.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("active-prot.bin"),
                    allowOverwrite: false
                )
            ])[0]
            let queuedTorrentID = protManager.enqueue([
                DownloadRequest(
                    accountID: "torrent",
                    remoteName: "",
                    providerID: .torrent,
                    engineID: .torrent,
                    resourceType: .torrent,
                    sourcePath: "magnet:?xt=urn:btih:2123456789abcdef0123456789abcdef01234567",
                    name: "queued.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: testRoot.appendingPathComponent("queued-prot.bin"),
                    allowOverwrite: false
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { protManager.jobs.first { $0.id == activeTorrentID }?.status == .downloading }

            let protected = protManager.protectedTorrentJobIDs
            check(
                protected.contains(interruptedTorrent.id),
                "protectedTorrentJobIDs: защищает .interrupted торрент"
            )
            check(
                protected.contains(failedTorrent.id),
                "protectedTorrentJobIDs: защищает .failed торрент"
            )
            check(
                protected.contains(pausedTorrent.id)
                    && protected.contains(activeTorrentID)
                    && protected.contains(queuedTorrentID),
                "protectedTorrentJobIDs: защищает .paused, активный и .queued торренты"
            )
            check(
                !protected.contains(completedTorrent.id) && !protected.contains(cancelledTorrent.id),
                "protectedTorrentJobIDs: исключает .completed и .cancelled торренты"
            )

            await protManager.cancel(jobID: queuedTorrentID)
            torrentHoldEngine.releasePause()
            await protManager.cancel(jobID: activeTorrentID)
        } catch {
            check(false, "Секция 9 упала с ошибкой: \(error.localizedDescription)")
        }

        // MARK: - 10. Launch recovery, in-place retry & network-recovery auto-resume

        print("-- Launch recovery, in-place retry & network-recovery auto-resume")
        do {
            let s10Root = testRoot.appendingPathComponent("section10", isDirectory: true)
            try FileManager.default.createDirectory(at: s10Root, withIntermediateDirectories: true)

            let s10HistoryURL = s10Root.appendingPathComponent("launch-history.json")
            let s10TorrentStore = TorrentSessionStore(root: s10Root.appendingPathComponent("torrents", isDirectory: true))
            let s10P2PStore = P2PResumeStore(baseDirectory: s10Root.appendingPathComponent("p2p-resume", isDirectory: true))
            let s10P2PEngine = P2PDownloadEngine(resumeStore: s10P2PStore)

            let torrentMeta = TorrentMetadata(
                infoHash: String(repeating: "b", count: 40),
                name: "recover.iso",
                controlName: "recover.iso",
                files: [TorrentFile(index: 1, pathComponents: [], length: 1024)],
                totalSize: 1024,
                pieceLength: 16384,
                isPrivate: false,
                sourceKind: .torrentFile,
                sanitizedMagnet: nil,
                warnings: []
            )
            let torrentInfo = TorrentJobInfo(
                metadata: torrentMeta,
                selectedIndices: [1],
                output: TorrentOutputPlan(
                    rootName: "recover.iso",
                    controlName: "recover.iso",
                    isDirectory: false,
                    relativePaths: [1: "recover.iso"],
                    warnings: []
                )
            )

            func makePersisted(
                engine: DownloadEngineKind,
                status: DownloadStatus,
                name: String,
                torrent: TorrentJobInfo? = nil,
                metadata: [String: String] = [:]
            ) -> DownloadJob {
                var job = DownloadJob(
                    accountID: "test",
                    remoteName: engine == .rclone ? "YD" : "",
                    publicKey: engine == .publicHTTP ? "https://disk.yandex.ru/d/s10" : nil,
                    providerID: engine == .torrent ? .torrent : (engine == .p2pShare ? .p2pShare : (engine == .ytdlp ? .media : (engine == .webkit ? .browser : (engine == .rclone ? .yandexDisk : .http)))),
                    engineID: engine,
                    resourceType: engine == .torrent ? .torrent : .file,
                    sourcePath: "https://example.com/\(name)",
                    name: name,
                    isDirectory: false,
                    destinationURL: s10Root.appendingPathComponent(name),
                    expectedSize: 1024,
                    allowOverwrite: false,
                    metadata: metadata,
                    torrent: torrent
                )
                job.status = status
                job.bytesDownloaded = 64
                return job
            }

            let ariaRecover = makePersisted(engine: .aria2, status: .downloading, name: "s10-aria.bin")
            let rcloneRecover = makePersisted(engine: .rclone, status: .queued, name: "s10-rclone.bin")
            let ytdlpRecover = makePersisted(engine: .ytdlp, status: .preparing, name: "s10-ytdlp.mp4")
            let torrentRecover = makePersisted(engine: .torrent, status: .downloading, name: "s10-torrent.iso", torrent: torrentInfo)
            try s10TorrentStore.saveSource(torrentRecover.id, data: Data("d4:infod4:name11:recover.isoee".utf8))

            let p2pRecover = makePersisted(engine: .p2pShare, status: .downloading, name: "s10-p2p-ok.bin")
            let p2pStaging = s10P2PStore.stagingDirectory(for: p2pRecover.id)
            try SecureFiles.ensurePrivateDirectory(p2pStaging)
            try s10P2PStore.save(
                P2PReceiverResumeState(
                    jobID: p2pRecover.id,
                    sessionId: "s10-sess",
                    baseURLString: "https://downdone.denbych.com",
                    secretString: "c2VjcmV0",
                    resumeTokenHex: String(repeating: "1", count: 64),
                    manifest: P2PManifest(
                        shareName: "s10-p2p-ok.bin",
                        totalSize: 1024,
                        isMultiFile: false,
                        files: [P2PFileEntry(id: 0, relPath: "s10-p2p-ok.bin", size: 1024)]
                    ),
                    currentFileIndex: 0,
                    currentFileOffset: 64,
                    completedFiles: [],
                    stagingRootPath: p2pStaging.path,
                    destinationDirectoryPath: s10Root.path,
                    allowOverwrite: false,
                    expiresAt: Date().addingTimeInterval(3600)
                )
            )

            let webkitInterrupted = makePersisted(engine: .webkit, status: .downloading, name: "s10-webkit.bin")
            let lanInterrupted = makePersisted(engine: .lanShare, status: .downloading, name: "s10-lan.bin")
            let p2pNoStateInterrupted = makePersisted(engine: .p2pShare, status: .downloading, name: "s10-p2p-no.bin")
            let alreadyInterrupted = makePersisted(engine: .aria2, status: .interrupted, name: "s10-prev-int.bin")

            try DownloadHistoryStore(fileURL: s10HistoryURL).save([
                ariaRecover, rcloneRecover, ytdlpRecover, torrentRecover, p2pRecover,
                webkitInterrupted, lanInterrupted, p2pNoStateInterrupted, alreadyInterrupted
            ])

            let s10LaunchManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: s10HistoryURL),
                p2pEngine: s10P2PEngine,
                torrentStore: s10TorrentStore,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            check(
                [ariaRecover.id, rcloneRecover.id, ytdlpRecover.id, torrentRecover.id, p2pRecover.id]
                    .allSatisfy { id in s10LaunchManager.jobs.first(where: { $0.id == id })?.status == .paused },
                "Section 10: recoverable unfinished jobs become .paused on launch"
            )
            check(
                [webkitInterrupted.id, lanInterrupted.id, p2pNoStateInterrupted.id, alreadyInterrupted.id]
                    .allSatisfy { id in s10LaunchManager.jobs.first(where: { $0.id == id })?.status == .interrupted },
                "Section 10: non-recoverable and previously .interrupted jobs become/stay .interrupted"
            )

            // Network recovery + in-place retry
            let networkEngine = NetworkTestEngine(kind: .aria2)
            let netManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: s10Root.appendingPathComponent("net-history.json")),
                aria2Engine: networkEngine,
                networkRetryDebounceSeconds: 0.05,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let okDest = s10Root.appendingPathComponent("net-ok.bin")
            networkEngine.configure(path: okDest.path, outcomes: [
                .fail(URLError(.notConnectedToInternet)),
                .complete
            ])
            let okID = netManager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/net-ok.bin",
                    name: "net-ok.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: okDest,
                    allowOverwrite: false
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { netManager.jobs.first(where: { $0.id == okID })?.status == .failed }
            check(netManager.isPendingNetworkRetry(okID), "Section 10: transient network failure marks pending auto-retry")
            netManager.handleNetworkRestored()
            let netRecovered = await waitUntil(timeout: 5) {
                netManager.jobs.first(where: { $0.id == okID })?.status == .completed
            }
            check(netRecovered, "Section 10: handleNetworkRestored auto-retries and completes")
            check(netManager.jobs.filter { $0.id == okID }.count == 1, "Section 10: auto-retry leaves no duplicate job")
            check(netManager.jobs.first(where: { $0.id == okID })?.allowOverwrite == true, "Section 10: in-place retry sets allowOverwrite = true")

            let permDest = s10Root.appendingPathComponent("net-perm.bin")
            networkEngine.configure(path: permDest.path, outcomes: [
                .fail(MediaError.downloadFailed("HTTP Error 404: Not Found")),
                .complete
            ])
            let permID = netManager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/net-perm.bin",
                    name: "net-perm.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: permDest,
                    allowOverwrite: false
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { netManager.jobs.first(where: { $0.id == permID })?.status == .failed }
            check(!netManager.isPendingNetworkRetry(permID), "Section 10: 404 permanent failure is not marked for auto-retry")
            netManager.handleNetworkRestored()
            try? await Task.sleep(nanoseconds: 120_000_000)
            check(networkEngine.attempts(forPath: permDest.path) == 1, "Section 10: permanent failure never auto-retries")

            // Removing a pending auto-retry job cancels auto-retry
            let removedDest = s10Root.appendingPathComponent("net-removed.bin")
            networkEngine.configure(path: removedDest.path, outcomes: [
                .fail(PublicAPIError.network("offline")),
                .complete
            ])
            let removedID = netManager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/net-removed.bin",
                    name: "net-removed.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: removedDest,
                    allowOverwrite: false
                )
            ])[0]
            _ = await waitUntil(timeout: 5) { netManager.jobs.first(where: { $0.id == removedID })?.status == .failed }
            check(netManager.isPendingNetworkRetry(removedID), "Section 10: PublicAPIError.network marks pending auto-retry")
            check(netManager.removeJob(jobID: removedID), "Section 10: removeJob removes failed job")
            check(!netManager.isPendingNetworkRetry(removedID), "Section 10: removeJob clears pending auto-retry")
            netManager.handleNetworkRestored()
            try? await Task.sleep(nanoseconds: 120_000_000)
            check(networkEngine.attempts(forPath: removedDest.path) == 1, "Section 10: removed job does not retry on handleNetworkRestored")

            // Max cap = 3
            let capDest = s10Root.appendingPathComponent("net-cap.bin")
            networkEngine.configure(path: capDest.path, outcomes: [
                .fail(Aria2EngineError.downloadFailed(2)),
                .fail(Aria2EngineError.downloadFailed(6)),
                .fail(Aria2EngineError.downloadFailed(28)),
                .fail(Aria2EngineError.downloadFailed(29)),
                .complete
            ])
            let capID = netManager.enqueue([
                DownloadRequest(
                    accountID: "http",
                    remoteName: "",
                    providerID: .http,
                    engineID: .aria2,
                    resourceType: .file,
                    sourcePath: "https://example.com/net-cap.bin",
                    name: "net-cap.bin",
                    isDirectory: false,
                    expectedSize: 100,
                    destinationURL: capDest,
                    allowOverwrite: false
                )
            ])[0]
            for round in 1...3 {
                _ = await waitUntil(timeout: 5) {
                    netManager.jobs.first(where: { $0.id == capID })?.status == .failed
                        && networkEngine.attempts(forPath: capDest.path) == round
                }
                netManager.handleNetworkRestored()
                _ = await waitUntil(timeout: 5) { networkEngine.attempts(forPath: capDest.path) == round + 1 }
            }
            _ = await waitUntil(timeout: 5) {
                netManager.jobs.first(where: { $0.id == capID })?.status == .failed
                    && networkEngine.attempts(forPath: capDest.path) == 4
            }
            check(!netManager.isPendingNetworkRetry(capID), "Section 10: auto-retry stops after max cap of 3")
            netManager.handleNetworkRestored()
            try? await Task.sleep(nanoseconds: 120_000_000)
            check(networkEngine.attempts(forPath: capDest.path) == 4, "Section 10: no 4th auto-retry beyond cap")
        } catch {
            check(false, "Section 10 failed with error: \(error.localizedDescription)")
        }

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 10.2 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func sha256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Helpers & Mocks

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private struct EmptyMediaCookies: MediaCookieProviding {
    func cookies(for platform: MediaPlatform) throws -> String? { nil }
}

private final class ControlledPublicAPI: YandexPublicAPIProtocol, @unchecked Sendable {
    private let partialURL: URL
    private let firstHalf: Data
    private let lock = NSLock()
    private var calls = 0

    init(partialURL: URL, firstHalf: Data) {
        self.partialURL = partialURL
        self.firstHalf = firstHalf
    }

    func callCount() -> Int {
        lock.withLock { calls }
    }

    private func nextAttempt() -> Int {
        lock.withLock {
            calls += 1
            return calls
        }
    }

    func resource(publicKey: String, path: String, limit: Int?, offset: Int?) async throws -> PublicResource {
        throw PublicAPIError.notFound
    }

    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        []
    }

    func downloadLink(publicKey: String, path: String) async throws -> URL {
        let attempt = nextAttempt()
        if attempt == 1 {
            try firstHalf.write(to: partialURL, options: [.atomic])
            // Suspend until cancelled by pause() or cancel().
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }
        return URL(string: "https://downloader.disk.yandex.ru/mock-file")!
    }
}

@MainActor
private final class ControlledPausableEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .aria2
    private var pauseRequested: Set<UUID> = []
    private var tasks: [UUID: Task<Void, Error>] = [:]

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        tasks[jobID]?.cancel()
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            tasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
        }
        switch job.metadata["mode"] {
        case "complete":
            progress(DownloadEngineProgress(bytes: 14, totalBytes: 14))
            return
        case "fail":
            throw Aria2EngineError.downloadFailed(8)
        default:
            progress(DownloadEngineProgress(bytes: 5, totalBytes: 14))
            let task = Task {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
            tasks[job.id] = task
            do {
                try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            } catch is CancellationError {
                if pauseRequested.remove(job.id) != nil {
                    throw DownloadEngineError.pausedByUser
                }
                throw CancellationError()
            }
        }
    }
}

@MainActor
private final class DelayedPauseEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind
    private let throwTorrentError: Bool
    private(set) var didReceivePause = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?

    init(kind: DownloadEngineKind, throwTorrentError: Bool) {
        self.kind = kind
        self.throwTorrentError = throwTorrentError
    }

    func pause(jobID: UUID) async {
        didReceivePause = true
    }

    func releasePause() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        progress(DownloadEngineProgress(bytes: 10, totalBytes: 100))
        await withCheckedContinuation { continuation in
            self.pauseContinuation = continuation
        }
        if throwTorrentError {
            throw TorrentEngineError.pausedByUser
        }
        throw DownloadEngineError.pausedByUser
    }
}

@MainActor
private final class ControlledMediaEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .ytdlp
    private var runCount = 0
    private var pauseRequested: Set<UUID> = []
    private var nonPausable: Set<UUID> = []
    private var tasks: [UUID: Task<Void, Error>] = [:]
    private var mergeContinuation: CheckedContinuation<Void, Never>?

    func pause(jobID: UUID) async {
        guard !nonPausable.contains(jobID) else { return }
        pauseRequested.insert(jobID)
        tasks[jobID]?.cancel()
    }

    func releaseMerge() {
        mergeContinuation?.resume()
        mergeContinuation = nil
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        runCount += 1
        defer {
            tasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
            nonPausable.remove(job.id)
        }
        if runCount == 1 {
            progress(DownloadEngineProgress(bytes: 500, totalBytes: 1000, stage: .downloading))
            let task = Task { try await Task.sleep(nanoseconds: 30_000_000_000) }
            tasks[job.id] = task
            do {
                try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            } catch is CancellationError {
                if pauseRequested.remove(job.id) != nil {
                    throw DownloadEngineError.pausedByUser
                }
                throw CancellationError()
            }
        } else {
            nonPausable.insert(job.id)
            progress(DownloadEngineProgress(bytes: 0, totalBytes: nil, stage: .merging, indeterminate: true))
            await withCheckedContinuation { continuation in
                self.mergeContinuation = continuation
            }
        }
    }
}

@MainActor
private final class MultiStepPauseEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .aria2
    private var pauseRequested: Set<UUID> = []
    private var tasks: [UUID: Task<Void, Error>] = [:]
    private var attempts: [UUID: Int] = [:]
    private var completeNextPaths: Set<String> = []

    func attemptCount(for jobID: UUID) -> Int {
        attempts[jobID] ?? 0
    }

    func completeOnNextRun(forPath path: String) {
        completeNextPaths.insert(path)
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        tasks[jobID]?.cancel()
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let count = (attempts[job.id] ?? 0) + 1
        attempts[job.id] = count
        defer {
            tasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
        }

        let destPath = job.destinationURL.standardizedFileURL.path
        if completeNextPaths.remove(destPath) != nil {
            progress(DownloadEngineProgress(bytes: 1000, totalBytes: 1000))
            return
        }

        if job.metadata["holdForever"] != "true" && count >= 3 {
            progress(DownloadEngineProgress(bytes: 1000, totalBytes: 1000))
            return
        }

        let bytes = Int64(min(900, count * 300))
        progress(DownloadEngineProgress(bytes: bytes, totalBytes: 1000))

        let task = Task { try await Task.sleep(nanoseconds: 30_000_000_000) }
        tasks[job.id] = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            if pauseRequested.remove(job.id) != nil {
                throw DownloadEngineError.pausedByUser
            }
            throw CancellationError()
        }
    }
}

@MainActor
private final class MockPausableRcloneEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .rclone

    func pause(jobID: UUID) async {}

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {}
}

@MainActor
private final class CleanupTrackingEngine: DownloadEngine {
    let kind: DownloadEngineKind = .ytdlp
    private(set) var cleanedJobIDs: [UUID] = []

    func cleanupRemovedJob(_ job: DownloadJob) {
        cleanedJobIDs.append(job.id)
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        if job.metadata["mode"] == "fail" {
            throw DownloadEngineError.unsupportedEngine
        }
        progress(DownloadEngineProgress(bytes: 100, totalBytes: 100))
    }
}

@MainActor
private final class NetworkTestEngine: DownloadEngine {
    enum Outcome {
        case complete
        case fail(Error)
    }

    let kind: DownloadEngineKind
    private var plans: [String: [Outcome]] = [:]
    private var attemptCounts: [String: Int] = [:]

    init(kind: DownloadEngineKind) {
        self.kind = kind
    }

    func configure(path: String, outcomes: [Outcome]) {
        plans[path] = outcomes
        attemptCounts[path] = 0
    }

    func attempts(forPath path: String) -> Int {
        attemptCounts[path, default: 0]
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let path = job.destinationURL.path
        attemptCounts[path, default: 0] += 1
        var list = plans[path] ?? []
        let outcome = list.isEmpty ? Outcome.complete : list.removeFirst()
        plans[path] = list

        switch outcome {
        case .complete:
            progress(DownloadEngineProgress(bytes: 100, totalBytes: 100))
        case .fail(let error):
            throw error
        }
    }
}

private final class TestServer {
    let port: Int
    let payloadSize: Int64
    let payloadSHA256: String
    private let process: Process
    private let scriptURL: URL

    init() throws {
        let serverCode = """
        import hashlib, sys, time
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from urllib.parse import urlparse

        PAYLOAD = bytes(range(256)) * 16384  # 4 MiB

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, fmt, *args): pass
            def do_HEAD(self): self.route(head=True)
            def do_GET(self): self.route(head=False)
            def route(self, head):
                path = urlparse(self.path).path
                if path == "/attachment":
                    body = b"attachment payload\\n"
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Content-Disposition", 'attachment; filename="report.txt"')
                    self.end_headers()
                    if not head: self.wfile.write(body)
                elif path == "/slow-range":
                    total = len(PAYLOAD)
                    start, end, status = 0, total - 1, 200
                    rh = self.headers.get("Range")
                    if rh and rh.startswith("bytes="):
                        spec = rh[6:].split(",", 1)[0].strip()
                        left, right = spec.split("-", 1)
                        if left: start = int(left)
                        if right: end = min(int(right), total - 1)
                        if start < total: status = 206
                    body = PAYLOAD[start:end + 1]
                    self.send_response(status)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Accept-Ranges", "bytes")
                    if status == 206:
                        self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                    self.end_headers()
                    if head: return
                    try:
                        for offset in range(0, len(body), 65536):
                            self.wfile.write(body[offset:offset + 65536])
                            self.wfile.flush()
                            time.sleep(0.35)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        print(f"PORT={server.server_address[1]}", flush=True)
        print(f"SHA256={hashlib.sha256(PAYLOAD).hexdigest()}", flush=True)
        server.serve_forever()
        """

        scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-verify10b-server-\(UUID().uuidString).py")
        try Data(serverCode.utf8).write(to: scriptURL)

        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["PYTHONUNBUFFERED": "1"]
        ) { _, new in new }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        let portLine = Self.readLine(stdout.fileHandleForReading)
        let hashLine = Self.readLine(stdout.fileHandleForReading)
        guard portLine.hasPrefix("PORT="),
              let parsedPort = Int(portLine.dropFirst("PORT=".count)),
              hashLine.hasPrefix("SHA256=") else {
            let errorData = stderr.fileHandleForReading.availableData
            let errorText = String(decoding: errorData, as: UTF8.self)
            process.terminate()
            try? FileManager.default.removeItem(at: scriptURL)
            throw NSError(
                domain: "Verify10B",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "bad server output: \(errorText)"]
            )
        }

        port = parsedPort
        payloadSHA256 = String(hashLine.dropFirst("SHA256=".count))
        payloadSize = Int64(4 * 1024 * 1024)
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: scriptURL)
    }

    private static func readLine(_ handle: FileHandle) -> String {
        var data = Data()
        while true {
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else {
                break
            }
            if byte.first == 0x0A { break }
            data.append(byte)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
