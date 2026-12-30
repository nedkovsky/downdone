import Foundation

@main
struct VerifyDownloads {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(
            timeout: TimeInterval = 90,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        // MARK: - Parser

        let collector = SnapshotCollector()
        let parser = RcloneStatsParser()
        let line = """
        {"time":"2026-11-23T17:19:10Z","level":"info","msg":"stats","stats":{"bytes":1048576,"totalBytes":41943040,"speed":2097152,"eta":19}}

        """
        let data = Data(line.utf8)
        parser.append(Data(data.prefix(40)), onStats: collector.append)
        parser.append(Data(data.dropFirst(40)), onStats: collector.append)

        let snapshots = collector.snapshots
        check(snapshots.count == 1, "JSON-stats парсер собирает строку из нескольких чанков")
        check(snapshots.first?.bytes == 1048576, "JSON-stats парсер читает bytes")
        check(snapshots.first?.totalBytes == 41943040, "JSON-stats парсер читает totalBytes")
        check(snapshots.first?.speed == 2097152, "JSON-stats парсер читает speed")
        check(snapshots.first?.eta == 19, "JSON-stats парсер читает eta в секундах")

        let zeroCollector = SnapshotCollector()
        let zeroParser = RcloneStatsParser()
        let zeroLine = #"{"level":"info","stats":{"bytes":0,"totalBytes":0,"speed":0,"eta":null}}"#
        zeroParser.append(Data(zeroLine.utf8), onStats: zeroCollector.append)
        zeroParser.flush(onStats: zeroCollector.append)
        check(zeroCollector.snapshots.count == 1, "парсер обрабатывает строку без завершающего перевода строки")
        check(zeroCollector.snapshots.first?.totalBytes == nil, "нулевой totalBytes не превращается в фиктивный объём")
        check(zeroCollector.snapshots.first?.speed == nil, "нулевая скорость не показывается как реальная")

        let errorLog = """
        {"level":"error","msg":"ERROR : file.bin: Failed to copy: connection reset by peer"}
        {"level":"notice","msg":"Failed to copyto with 2 errors: last error was: connection reset by peer"}
        """
        let parsedError = DownloadErrorParser.message(fromJSONLogs: errorLog) ?? ""
        check(parsedError.contains("connection reset"), "ошибка извлекается из JSON-логов")
        check(!parsedError.lowercased().contains("token"), "ошибка не содержит токенов")

        let sanitized = RcloneService.sanitizedErrorMessage(
            "2026/11/23 17:00:00 ERROR : token = supersecretvalue\ntoken: abc123"
        )
        check(!sanitized.contains("supersecretvalue") && !sanitized.contains("abc123"), "секреты маскируются в тексте ошибки")

        // MARK: - Command builder

        let commandRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: commandRoot, withIntermediateDirectories: true)

        let fileDestination = commandRoot.appendingPathComponent("файл с пробелами --dry-run.txt")
        let fileJob = DownloadJob(
            accountID: "test",
            remoteName: "YD",
            sourcePath: "Загрузки/for egor/IMG_5087.heic",
            name: "--dry-run",
            isDirectory: false,
            destinationURL: fileDestination,
            expectedSize: 2709831,
            allowOverwrite: false
        )
        let fileArguments = DownloadManager.downloadArguments(for: fileJob)
        check(fileArguments.first == "copyto", "для файла используется copyto")
        check(fileArguments[1] == "YD:Загрузки/for egor/IMG_5087.heic", "source передаётся как отдельный аргумент")
        check(fileArguments[2] == fileDestination.path, "destination передаётся как отдельный аргумент")
        check(fileArguments.contains("8") && fileArguments.contains("100M"), "переданы multi-thread параметры")
        check(fileArguments.contains("10") && fileArguments.contains("20"), "переданы retries параметры")
        check(!fileArguments.contains("--inplace"), "no --inplace flag")
        check(fileArguments.contains("--partial-suffix") && fileArguments.contains(".downdone.part"), "uses --partial-suffix .downdone.part")
        check(fileArguments.contains("--retries-sleep"), "uses --retries-sleep")
        check(fileArguments.contains("--use-json-log"), "включён структурированный JSON-лог")
        check(!fileArguments.contains("sync") && !fileArguments.contains("move") && !fileArguments.contains("delete"), "нет sync/move/delete")
        check(fileArguments.filter { $0 == "--dry-run" }.isEmpty, "имя файла не становится отдельной опцией")

        let folderDestination = commandRoot.appendingPathComponent("папка назначения")
        let folderJob = DownloadJob(
            accountID: "test",
            remoteName: "YD",
            sourcePath: "Загрузки/for egor",
            name: "for egor",
            isDirectory: true,
            destinationURL: folderDestination,
            expectedSize: nil,
            allowOverwrite: true
        )
        let folderArguments = DownloadManager.downloadArguments(for: folderJob)
        check(folderArguments.first == "copy", "для папки используется copy")
        check(folderArguments.contains("--create-empty-src-dirs"), "папка сохраняет пустые вложенные каталоги")
        check(
            RcloneService.joinedRemotePath(parent: "Загрузки/for egor", child: "IMG_5087.heic") == "Загрузки/for egor/IMG_5087.heic",
            "полный путь для вложенного файла собирается из текущей папки"
        )
        check(
            RcloneService.joinedRemotePath(parent: "", child: "Загрузки") == "Загрузки",
            "путь в корне remote не получает ведущий слэш"
        )

        let rcEndpoint = RcloneRCEndpoint(
            port: 45678,
            username: "test-rc-user",
            password: "test-rc-pass"
        )
        let rcArguments = DownloadManager.downloadArguments(for: fileJob, rcEndpoint: rcEndpoint)
        check(rcArguments.contains("--rc"), "RC API включён флагом --rc")
        check(rcArguments.contains("127.0.0.1:45678"), "RC API привязан к loopback и выделенному порту")
        check(
            !rcArguments.contains("--rc-user") && !rcArguments.contains("--rc-pass"),
            "RC-учётные данные не передаются в аргументах процесса"
        )
        check(
            !rcArguments.contains("test-rc-user") && !rcArguments.contains("test-rc-pass"),
            "RC-учётные данные отсутствуют в командной строке"
        )
        let rcEnvironment = DownloadManager.rcEnvironment(for: rcEndpoint)
        check(rcEnvironment?["RCLONE_RC_USER"] == "test-rc-user", "RC-пользователь передаётся через окружение")
        check(rcEnvironment?["RCLONE_RC_PASS"] == "test-rc-pass", "RC-пароль передаётся через окружение")

        guard let executablePath = RcloneLocator.candidates(customPath: nil).first else {
            print("FAIL: rclone не найден")
            exit(1)
        }

        // Deterministic offline backend: a private wrapper supplies a temporary
        // config with an alias remote named YD rooted in a TEMP directory. The
        // user's real rclone.conf is never read or modified. No cloud traffic.
        func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        let rcloneFixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-rclone-\(UUID().uuidString)", isDirectory: true)
        let remoteRoot = rcloneFixtureRoot.appendingPathComponent("remote", isDirectory: true)
        let configURL = rcloneFixtureRoot.appendingPathComponent("rclone-test.conf")
        let wrapperURL = rcloneFixtureRoot.appendingPathComponent("rclone-test-wrapper.sh")
        do {
            try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
            try Data("[YD]\ntype = alias\nremote = \(remoteRoot.path)\n".utf8).write(to: configURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            let wrapper = """
            #!/bin/sh
            exec \(shellQuote(executablePath)) --config \(shellQuote(configURL.path)) --bwlimit 1M --local-no-clone "$@"
            """
            try Data(wrapper.utf8).write(to: wrapperURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperURL.path)
        } catch {
            print("FAIL: подготовка локального rclone backend: \(error)")
            exit(1)
        }
        defer { try? FileManager.default.removeItem(at: rcloneFixtureRoot) }

        let service = RcloneService(executableURL: wrapperURL)
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-history-\(UUID().uuidString).json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            serviceProvider: { _ in service }
        )

        let space = QueueSpacePeer()
        var spaceManager = DownloadManager(maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: rcloneFixtureRoot.appendingPathComponent("queue.json")),
            serviceProvider: { _ in service })
        func fromCard() -> UUID {
            spaceManager.enqueueSpaceFile(session: space, itemId: "item", contentVersion: "v1",
                destination: rcloneFixtureRoot.appendingPathComponent("receive.bin"))
        }
        let shared = fromCard()
        check(shared == fromCard(), "Space card reuses queue ID")
        let receiving = await waitUntil(timeout: 3) { spaceManager.jobs.first?.bytesDownloaded == 17 }
        check(receiving && spaceManager.jobs.count == 1, "Space progress reaches main queue")
        await spaceManager.pause(jobID: shared)
        check(spaceManager.jobs.first?.status == .paused, "Main queue pauses card")
        spaceManager.saveHistoryNow()
        spaceManager = DownloadManager(maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: rcloneFixtureRoot.appendingPathComponent("queue.json")),
            serviceProvider: { _ in service })
        check(spaceManager.jobs.first?.id == shared && spaceManager.jobs.first?.status == .paused,
              "Space history restores identity without a grant")
        check(fromCard() == shared, "Card resumes main job")
        let resumed = await waitUntil(timeout: 3) { spaceManager.jobs.first?.bytesDownloaded == 23 }
        check(resumed, "Space checkpoint resumed")
        await spaceManager.cancel(jobID: shared)
        check(spaceManager.jobs.first?.status == .cancelled, "Space cancel is terminal")
        let fresh = fromCard()
        let done = await waitUntil(timeout: 3) { spaceManager.jobs.last?.status == .completed }
        check(fresh != shared && done, "Space completion after cancellation")
        let bad = fromCard()
        let failedIntegrity = await waitUntil(timeout: 3) {
            spaceManager.jobs.first(where: { $0.id == bad })?.status == .failed
        }
        check(failedIntegrity, "Space integrity failure reaches queue")

        // MARK: - Local folder download and names

        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-fixture-\(UUID().uuidString)", isDirectory: true)
        let sourceDirectory = fixtureRoot.appendingPathComponent("Источник с пробелами", isDirectory: true)
        let nestedDirectory = sourceDirectory.appendingPathComponent("Вложенная папка", isDirectory: true)
        let emptyDirectory = sourceDirectory.appendingPathComponent("Пустая папка", isDirectory: true)
        let destinationDirectory = fixtureRoot.appendingPathComponent("Назначение", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            try Data("корневой файл".utf8).write(to: sourceDirectory.appendingPathComponent("файл с пробелами.txt"))
            try Data("вложенный файл".utf8).write(to: nestedDirectory.appendingPathComponent("кириллица.txt"))
        } catch {
            print("FAIL: подготовка локального fixture: \(error)")
            failures += 1
        }

        let folderTarget = destinationDirectory.appendingPathComponent("Источник с пробелами", isDirectory: true)
        let folderRequest = DownloadRequest(
            accountID: "test",
            remoteName: "",
            sourcePath: sourceDirectory.path,
            name: "Источник с пробелами",
            isDirectory: true,
            expectedSize: nil,
            destinationURL: folderTarget,
            allowOverwrite: false
        )
        let folderIDs = manager.enqueue([folderRequest])
        let folderFinished = await waitUntil {
            manager.jobs.first(where: { $0.id == folderIDs.first })?.status.isTerminal == true
        }
        let folderJobState = manager.jobs.first(where: { $0.id == folderIDs.first })
        print("Локальная папка: status=\(folderJobState?.status.rawValue ?? "nil")")
        if let error = folderJobState?.errorMessage { print("  error=\(error)") }
        check(folderFinished, "загрузка папки завершилась")
        check(folderJobState?.status == .completed, "папка скачана успешно")
        check(
            FileManager.default.fileExists(atPath: folderTarget.appendingPathComponent("файл с пробелами.txt").path),
            "кириллица и пробелы в имени файла сохранены"
        )
        check(
            FileManager.default.fileExists(atPath: folderTarget.appendingPathComponent("Вложенная папка/кириллица.txt").path),
            "структура вложенной папки сохранена"
        )
        check(
            FileManager.default.fileExists(atPath: folderTarget.appendingPathComponent("Пустая папка").path),
            "пустая папка сохранена"
        )

        // MARK: - Conflict protection

        let conflictSource = fixtureRoot.appendingPathComponent("replacement.txt")
        let conflictDestination = fixtureRoot.appendingPathComponent("conflict.txt")
        try? Data("new content".utf8).write(to: conflictSource)
        try? Data("old content".utf8).write(to: conflictDestination)

        let conflictRequest = DownloadRequest(
            accountID: "test",
            remoteName: "",
            sourcePath: conflictSource.path,
            name: "conflict.txt",
            isDirectory: false,
            expectedSize: 11,
            destinationURL: conflictDestination,
            allowOverwrite: false
        )
        let conflictID = manager.enqueue([conflictRequest]).first
        let conflictFinished = await waitUntil {
            manager.jobs.first(where: { $0.id == conflictID })?.status.isTerminal == true
        }
        let conflictJob = manager.jobs.first(where: { $0.id == conflictID })
        check(conflictFinished && conflictJob?.status == .failed, "существующий файл без разрешения не перезаписывается")
        check(
            (try? String(contentsOf: conflictDestination, encoding: .utf8)) == "old content",
            "исходный файл остался нетронутым"
        )

        let replaceRequest = DownloadRequest(
            accountID: "test",
            remoteName: "",
            sourcePath: conflictSource.path,
            name: "conflict.txt",
            isDirectory: false,
            expectedSize: 11,
            destinationURL: conflictDestination,
            allowOverwrite: true
        )
        let replaceID = manager.enqueue([replaceRequest]).first
        let replaceFinished = await waitUntil {
            manager.jobs.first(where: { $0.id == replaceID })?.status.isTerminal == true
        }
        check(replaceFinished && manager.jobs.first(where: { $0.id == replaceID })?.status == .completed, "явная замена выполняется")
        check(
            (try? String(contentsOf: conflictDestination, encoding: .utf8)) == "new content",
            "явная замена обновила файл"
        )

        // MARK: - Local rclone backend downloads, queue and progress

        func writeFixtureFile(at url: URL, size: Int64, seed: UInt8) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let chunkSize = 1 << 20
            var remaining = size
            var chunk = Data()
            while remaining > 0 {
                let count = Int(min(Int64(chunkSize), remaining))
                chunk = Data(repeating: seed, count: count)
                try handle.write(contentsOf: chunk)
                remaining -= Int64(count)
            }
        }

        let remoteFiles: [(name: String, path: String, size: Int64)] = [
            ("IMG_5087.heic", "Загрузки/for egor/IMG_5087.heic", 1_572_864),
            ("IMG_5088.heic", "Загрузки/for egor/IMG_5088.heic", 1_048_576),
            ("IMG_5089.heic", "Загрузки/for egor/IMG_5089.heic", 786_432)
        ]

        do {
            for (index, file) in remoteFiles.enumerated() {
                try writeFixtureFile(
                    at: remoteRoot.appendingPathComponent(file.path),
                    size: file.size,
                    seed: UInt8(0x40 + index)
                )
            }
        } catch {
            print("FAIL: подготовка файлов локального remote: \(error)")
            failures += 1
        }

        let remoteRequests = remoteFiles.map { file in
            DownloadRequest(
                accountID: "test",
                remoteName: "YD",
                sourcePath: file.path,
                name: file.name,
                isDirectory: false,
                expectedSize: file.size,
                destinationURL: remoteRoot.appendingPathComponent(file.name),
                allowOverwrite: false
            )
        }
        let remoteIDs = manager.enqueue(remoteRequests)
        var observedSleepAssertion = false

        let remoteDone = await waitUntil(timeout: 120) {
            if manager.isSleepPrevented { observedSleepAssertion = true }
            return manager.jobs
                .filter { remoteIDs.contains($0.id) }
                .allSatisfy { $0.status.isTerminal }
        }

        let remoteJobs = manager.jobs.filter { remoteIDs.contains($0.id) }
        check(remoteDone, "очередь из трёх файлов завершилась")
        check(remoteJobs.allSatisfy { $0.status == .completed }, "все три файла скачаны успешно")
        check(observedSleepAssertion, "защита от сна включалась во время загрузки")

        for (index, file) in remoteFiles.enumerated() {
            let destination = remoteRoot.appendingPathComponent(file.name)
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value
            check(size == file.size, "файл \(file.name) сохранён с исходным размером")
            if index > 0, let previous = remoteJobs.first(where: { $0.name == remoteFiles[index - 1].name }),
               let current = remoteJobs.first(where: { $0.name == file.name }),
               let previousFinished = previous.completedAt,
               let currentStarted = current.startedAt {
                check(currentStarted >= previousFinished, "задание \(file.name) стартовало после завершения предыдущего")
            }
        }

        // MARK: - Local RC endpoint and repeated download

        if let endpoint = RcloneRCEndpoint.make() {
            check(endpoint.port > 0, "RC-порт выделен")
            check(endpoint.statsURL.host == "127.0.0.1", "RC API слушает только loopback")
            check(!endpoint.username.isEmpty && !endpoint.password.isEmpty, "RC API защищён случайными учётными данными")
        } else {
            check(false, "RC endpoint создаётся")
        }

        if let firstRemoteID = remoteIDs.first {
            let redownloadID = manager.redownload(jobID: firstRemoteID)
            check(redownloadID != nil, "повторная загрузка завершённого задания создаёт новое выполнение")
            if let redownloadID {
                let redownloadDone = await waitUntil(timeout: 30) {
                    manager.jobs.first(where: { $0.id == redownloadID })?.status.isTerminal == true
                }
                check(
                    redownloadDone && manager.jobs.first(where: { $0.id == redownloadID })?.status == .completed,
                    "повторная загрузка completed завершается успешно"
                )
            }
        }

        // MARK: - Cancel active, cancel queued, retry

        let cancelRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-cancel-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cancelRoot, withIntermediateDirectories: true)
        let queuedSource = fixtureRoot.appendingPathComponent("queued.txt")
        try? Data("queued content".utf8).write(to: queuedSource)

        let longSize: Int64 = 16 * 1024 * 1024
        do {
            try writeFixtureFile(
                at: remoteRoot.appendingPathComponent("Загрузки/master_tseh_2026_4K.mov"),
                size: longSize,
                seed: 0x7A
            )
        } catch {
            print("FAIL: подготовка файла для отмены: \(error)")
            failures += 1
        }

        let longRequest = DownloadRequest(
            accountID: "test",
            remoteName: "YD",
            sourcePath: "Загрузки/master_tseh_2026_4K.mov",
            name: "master_tseh_2026_4K.mov",
            isDirectory: false,
            expectedSize: longSize,
            destinationURL: cancelRoot.appendingPathComponent("master_tseh_2026_4K.mov"),
            allowOverwrite: true
        )
        let queuedRequest = DownloadRequest(
            accountID: "test",
            remoteName: "",
            sourcePath: queuedSource.path,
            name: "queued.txt",
            isDirectory: false,
            expectedSize: 14,
            destinationURL: cancelRoot.appendingPathComponent("queued.txt"),
            allowOverwrite: false
        )
        let cancelIDs = manager.enqueue([longRequest, queuedRequest])
        guard let longID = cancelIDs.first, let queuedID = cancelIDs.last else {
            print("FAIL: не удалось поставить задания отмены")
            exit(1)
        }

        let started = await waitUntil(timeout: 30) {
            guard let job = manager.jobs.first(where: { $0.id == longID }) else { return false }
            return job.status == .downloading && job.bytesDownloaded > 0
        }
        let longJob = manager.jobs.first(where: { $0.id == longID })
        check(started, "активная загрузка началась")
        check((longJob?.bytesDownloaded ?? 0) > 0, "скачанный объём обновляется")
        if let progress = longJob?.progress {
            check(progress > 0 && progress < 1, "прогресс находится между 0% и 100%")
        } else {
            check(false, "прогресс рассчитан по данным rclone")
        }

        let speedObserved = await waitUntil(timeout: 10) {
            guard let job = manager.jobs.first(where: { $0.id == longID }) else { return false }
            return (job.speed ?? 0) > 0 || job.status.isTerminal
        }
        check(speedObserved && (manager.jobs.first(where: { $0.id == longID })?.speed ?? 0) > 0, "скорость загрузки отображается")
        check(manager.isSleepPrevented, "IOPM assertion активен при скачивании")

        await manager.cancel(jobID: queuedID)
        check(
            manager.jobs.first(where: { $0.id == queuedID })?.status == .cancelled,
            "задание в очереди отменено"
        )

        let retriedID = manager.retry(jobID: queuedID)
        check(retriedID == queuedID, "повтор отменённого задания переиспользует тот же UUID на месте")
        check(manager.jobs.filter { $0.id == queuedID }.count == 1, "повтор не оставляет дубликат в jobs")
        if let retriedID {
            check(
                manager.jobs.first(where: { $0.id == retriedID })?.status == .queued,
                "повторное задание встало в очередь"
            )
        }

        await manager.cancel(jobID: longID)
        check(
            manager.jobs.first(where: { $0.id == longID })?.status == .cancelled,
            "активная загрузка отменена"
        )

        let partialDestination = longRequest.destinationURL
        if FileManager.default.fileExists(atPath: partialDestination.path) {
            try? FileManager.default.removeItem(at: partialDestination)
        }

        if let retriedID {
            let retriedDone = await waitUntil(timeout: 30) {
                manager.jobs.first(where: { $0.id == retriedID })?.status.isTerminal == true
            }
            check(
                retriedDone && manager.jobs.first(where: { $0.id == retriedID })?.status == .completed,
                "после отмены автоматически запущено следующее задание"
            )
            check(
                FileManager.default.fileExists(atPath: cancelRoot.appendingPathComponent("queued.txt").path),
                "повторное задание сохранило файл"
            )
        }

        check(!manager.isSleepPrevented, "IOPM assertion освобождён после завершения всех заданий")

        // MARK: - Failure does not block next job

        let failSource = fixtureRoot.appendingPathComponent("does-not-exist.bin")
        let goodSource = fixtureRoot.appendingPathComponent("after-failure.txt")
        try? Data("after failure".utf8).write(to: goodSource)
        let failureRequests = [
            DownloadRequest(
                accountID: "test",
                remoteName: "",
                sourcePath: failSource.path,
                name: "does-not-exist.bin",
                isDirectory: false,
                expectedSize: nil,
                destinationURL: cancelRoot.appendingPathComponent("does-not-exist.bin"),
                allowOverwrite: false
            ),
            DownloadRequest(
                accountID: "test",
                remoteName: "",
                sourcePath: goodSource.path,
                name: "after-failure.txt",
                isDirectory: false,
                expectedSize: 13,
                destinationURL: cancelRoot.appendingPathComponent("after-failure.txt"),
                allowOverwrite: false
            )
        ]
        let failureIDs = manager.enqueue(failureRequests)
        let failureDone = await waitUntil(timeout: 65) {
            manager.jobs.filter { failureIDs.contains($0.id) }.allSatisfy { $0.status.isTerminal }
        }
        let failedJob = manager.jobs.first(where: { $0.id == failureIDs[0] })
        let goodJob = manager.jobs.first(where: { $0.id == failureIDs[1] })
        check(failureDone && failedJob?.status == .failed, "ошибка одного задания фиксируется")
        check(goodJob?.status == .completed, "ошибка не блокирует следующее задание")

        // MARK: - Launch recovery, in-place retry & network-recovery auto-resume

        let upgradeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-upgrade-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: upgradeRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: upgradeRoot) }

        let recoveryHistoryURL = upgradeRoot.appendingPathComponent("recovery-history.json")
        let recoveryTorrentStore = TorrentSessionStore(
            root: upgradeRoot.appendingPathComponent("torrents", isDirectory: true)
        )
        let recoveryP2PStore = P2PResumeStore(
            baseDirectory: upgradeRoot.appendingPathComponent("p2p-resume", isDirectory: true)
        )
        let recoveryP2PEngine = P2PDownloadEngine(resumeStore: recoveryP2PStore)

        func makePersistedJob(
            engine: DownloadEngineKind,
            status: DownloadStatus,
            name: String,
            metadata: [String: String] = [:],
            torrent: TorrentJobInfo? = nil,
            bytesDownloaded: Int64 = 128
        ) -> DownloadJob {
            var job = DownloadJob(
                accountID: "test",
                remoteName: engine == .rclone ? "YD" : "",
                publicKey: engine == .publicHTTP ? "https://disk.yandex.ru/d/test" : nil,
                providerID: engine == .torrent ? .torrent : (engine == .p2pShare ? .p2pShare : (engine == .ytdlp ? .media : (engine == .webkit ? .browser : (engine == .rclone ? .yandexDisk : .http)))),
                engineID: engine,
                resourceType: engine == .torrent ? .torrent : .file,
                sourcePath: "https://example.com/\(name)",
                name: name,
                isDirectory: false,
                destinationURL: upgradeRoot.appendingPathComponent(name),
                expectedSize: 1024,
                allowOverwrite: false,
                metadata: metadata,
                torrent: torrent
            )
            job.status = status
            job.bytesDownloaded = bytesDownloaded
            return job
        }

        let sampleTorrentMeta = TorrentMetadata(
            infoHash: String(repeating: "a", count: 40),
            name: "sample.iso",
            controlName: "sample.iso",
            files: [TorrentFile(index: 1, pathComponents: [], length: 1024)],
            totalSize: 1024,
            pieceLength: 16384,
            isPrivate: false,
            sourceKind: .torrentFile,
            sanitizedMagnet: nil,
            warnings: []
        )
        let sampleTorrentInfo = TorrentJobInfo(
            metadata: sampleTorrentMeta,
            selectedIndices: [1],
            output: TorrentOutputPlan(
                rootName: "sample.iso",
                controlName: "sample.iso",
                isDirectory: false,
                relativePaths: [1: "sample.iso"],
                warnings: []
            )
        )

        let recRclone = makePersistedJob(engine: .rclone, status: .downloading, name: "rec-rclone.bin")
        let recPublic = makePersistedJob(engine: .publicHTTP, status: .queued, name: "rec-public.bin")
        let recAria2 = makePersistedJob(engine: .aria2, status: .preparing, name: "rec-aria2.bin")
        let recCloud = makePersistedJob(engine: .cloudPublic, status: .downloading, name: "rec-cloud.bin")
        let recYtdlp = makePersistedJob(engine: .ytdlp, status: .downloading, name: "rec-ytdlp.mp4")
        let recICloud = makePersistedJob(engine: .iCloudDrive, status: .downloading, name: "rec-icloud.bin")
        let recBrowserStatic = makePersistedJob(
            engine: .aria2,
            status: .downloading,
            name: "rec-browser-static.zip",
            metadata: ["browserDownload": "true", "browserStaticDirectURL": "true"]
        )
        let recTorrent = makePersistedJob(
            engine: .torrent,
            status: .downloading,
            name: "rec-torrent.iso",
            torrent: sampleTorrentInfo
        )
        try? recoveryTorrentStore.saveSource(recTorrent.id, data: Data("d4:infod4:name10:sample.isoee".utf8))

        let recP2P = makePersistedJob(engine: .p2pShare, status: .downloading, name: "rec-p2p.bin")
        let p2pStaging = recoveryP2PStore.stagingDirectory(for: recP2P.id)
        try? SecureFiles.ensurePrivateDirectory(p2pStaging)
        try? recoveryP2PStore.save(
            P2PReceiverResumeState(
                jobID: recP2P.id,
                sessionId: "sess-rec",
                baseURLString: "https://downdone.denbych.com",
                secretString: "c2VjcmV0",
                resumeTokenHex: String(repeating: "0", count: 64),
                manifest: P2PManifest(
                    shareName: "rec-p2p.bin",
                    totalSize: 1024,
                    isMultiFile: false,
                    files: [P2PFileEntry(id: 0, relPath: "rec-p2p.bin", size: 1024)]
                ),
                currentFileIndex: 0,
                currentFileOffset: 128,
                completedFiles: [],
                stagingRootPath: p2pStaging.path,
                destinationDirectoryPath: upgradeRoot.path,
                allowOverwrite: false,
                expiresAt: Date().addingTimeInterval(3600)
            )
        )

        let nonRecWebkit = makePersistedJob(engine: .webkit, status: .downloading, name: "nonrec-webkit.bin")
        let nonRecLAN = makePersistedJob(engine: .lanShare, status: .downloading, name: "nonrec-lan.bin")
        let nonRecBrowserEphemeral = makePersistedJob(
            engine: .aria2,
            status: .downloading,
            name: "nonrec-browser.bin",
            metadata: ["browserDownload": "true"]
        )
        let nonRecTorrentNoSource = makePersistedJob(
            engine: .torrent,
            status: .downloading,
            name: "nonrec-torrent.iso",
            torrent: sampleTorrentInfo
        )
        let nonRecP2PNoState = makePersistedJob(engine: .p2pShare, status: .downloading, name: "nonrec-p2p.bin")
        let prevInterrupted = makePersistedJob(engine: .aria2, status: .interrupted, name: "prev-interrupted.bin")

        let allRecoveryJobs = [
            recRclone, recPublic, recAria2, recCloud, recYtdlp, recICloud,
            recBrowserStatic, recTorrent, recP2P,
            nonRecWebkit, nonRecLAN, nonRecBrowserEphemeral, nonRecTorrentNoSource, nonRecP2PNoState,
            prevInterrupted
        ]
        try? DownloadHistoryStore(fileURL: recoveryHistoryURL).save(allRecoveryJobs)

        let recoveryManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: recoveryHistoryURL),
            p2pEngine: recoveryP2PEngine,
            torrentStore: recoveryTorrentStore,
            serviceProvider: { _ in service }
        )
        let recoverableIDs = [
            recRclone.id, recPublic.id, recAria2.id, recCloud.id, recYtdlp.id,
            recICloud.id, recBrowserStatic.id, recTorrent.id, recP2P.id
        ]
        let nonRecoverableIDs = [
            nonRecWebkit.id, nonRecLAN.id, nonRecBrowserEphemeral.id,
            nonRecTorrentNoSource.id, nonRecP2PNoState.id, prevInterrupted.id
        ]
        check(
            recoverableIDs.allSatisfy { id in recoveryManager.jobs.first(where: { $0.id == id })?.status == .paused },
            "launch recovery: recoverable unfinished jobs transition to .paused"
        )
        check(
            nonRecoverableIDs.allSatisfy { id in recoveryManager.jobs.first(where: { $0.id == id })?.status == .interrupted },
            "launch recovery: non-recoverable unfinished and previously .interrupted jobs become/stay .interrupted"
        )
        check(recoveryManager.activeJobs.isEmpty, "launch recovery: promoted .paused jobs do not auto-start")
        check(
            DownloadHistoryStore(fileURL: recoveryHistoryURL).load().first(where: { $0.id == recAria2.id })?.status == .paused,
            "launch recovery: promoted .paused status is persisted back to history"
        )

        // Error classification matrix
        check(
            DownloadManager.isTransientNetworkError(URLError(.notConnectedToInternet))
                && DownloadManager.isTransientNetworkError(URLError(.networkConnectionLost))
                && DownloadManager.isTransientNetworkError(URLError(.timedOut))
                && DownloadManager.isTransientNetworkError(URLError(.cannotFindHost))
                && DownloadManager.isTransientNetworkError(URLError(.cannotConnectToHost))
                && DownloadManager.isTransientNetworkError(URLError(.dnsLookupFailed))
                && DownloadManager.isTransientNetworkError(URLError(.dataNotAllowed))
                && DownloadManager.isTransientNetworkError(URLError(.internationalRoamingOff))
                && DownloadManager.isTransientNetworkError(PublicAPIError.network("offline"))
                && DownloadManager.isTransientNetworkError(HTTPProbeError.network("timeout"))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(2))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(6))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(19))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(22))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(28))
                && DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(29))
                && DownloadManager.isTransientNetworkError(DownloadEngineError.rcloneTimedOut)
                && DownloadManager.isTransientNetworkError(P2PShareError.natFailure)
                && DownloadManager.isTransientNetworkError(P2PShareError.signalingFailed(code: "WS_CLOSED", message: "Connection closed"))
                && DownloadManager.isTransientNetworkError(P2PShareError.protocolError("connection reset by peer"))
                && DownloadManager.isTransientNetworkError(DownloadEngineError.rcloneFailed("dial tcp: lookup example.com: no such host"))
                && DownloadManager.isTransientNetworkError(MediaError.downloadFailed("HTTP connection timed out")),
            "network classifier: transient network errors return true"
        )
        check(
            !DownloadManager.isTransientNetworkError(Aria2EngineError.destinationExists)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.destinationUnavailable)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.sizeMismatch(expected: 10, actual: 5))
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.notInstalled)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.unsupportedResource)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.webPage)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.invalidSourceURL)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.partialFromDifferentURL)
                && !DownloadManager.isTransientNetworkError(Aria2EngineError.downloadFailed(8))
                && !DownloadManager.isTransientNetworkError(TorrentEngineError.insufficientSpace)
                && !DownloadManager.isTransientNetworkError(TorrentEngineError.controlConflict)
                && !DownloadManager.isTransientNetworkError(TorrentEngineError.verificationFailed("hash"))
                && !DownloadManager.isTransientNetworkError(DownloadEngineError.unsupportedEngine)
                && !DownloadManager.isTransientNetworkError(DownloadEngineError.pausedByUser)
                && !DownloadManager.isTransientNetworkError(DownloadEngineError.rcloneFailed("HTTP 404 object not found"))
                && !DownloadManager.isTransientNetworkError(DownloadEngineError.rcloneFailed("401 Unauthorized"))
                && !DownloadManager.isTransientNetworkError(MediaError.downloadFailed("HTTP Error 403: Forbidden"))
                && !DownloadManager.isTransientNetworkError(P2PShareError.signalingFailed(code: "SESSION_REVOKED", message: ""))
                && !DownloadManager.isTransientNetworkError(P2PShareError.signalingFailed(code: "SESSION_EXPIRED", message: ""))
                && !DownloadManager.isTransientNetworkError(P2PShareError.signalingFailed(code: "SESSION_COMPLETED", message: ""))
                && !DownloadManager.isTransientNetworkError(P2PShareError.signalingFailed(code: "SESSION_NOT_FOUND", message: ""))
                && !DownloadManager.isTransientNetworkError(P2PShareError.resumeExpired)
                && !DownloadManager.isTransientNetworkError(P2PShareError.authFailed("AUTH_REJECTED"))
                && !DownloadManager.isTransientNetworkError(P2PShareError.sha256Mismatch("file.bin"))
                && !DownloadManager.isTransientNetworkError(CancellationError()),
            "network classifier: permanent errors return false"
        )

        // End-to-end in-place retry & network-recovery auto-resume tests
        let netEngine = ScriptedDownloadEngine(kind: .aria2)
        let netTorrentEngine = ScriptedDownloadEngine(kind: .torrent)
        let netTorrentStore = TorrentSessionStore(
            root: upgradeRoot.appendingPathComponent("net-torrents", isDirectory: true)
        )
        let netManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: upgradeRoot.appendingPathComponent("net-history.json")),
            aria2Engine: netEngine,
            torrentEngine: netTorrentEngine,
            torrentStore: netTorrentStore,
            networkRetryDebounceSeconds: 0.05,
            serviceProvider: { _ in service }
        )

        // 1) Transient failure -> pending auto-retry -> handleNetworkRestored -> completes in-place
        netEngine.enqueuePlan(
            forPath: upgradeRoot.appendingPathComponent("net-recover.bin").path,
            outcomes: [
                .progressThenFail(bytes: 320, total: 1000, error: URLError(.notConnectedToInternet)),
                .complete(total: 1000)
            ]
        )
        let recoverID = netManager.enqueue([
            DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/net-recover.bin",
                name: "net-recover.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: upgradeRoot.appendingPathComponent("net-recover.bin"),
                allowOverwrite: false
            )
        ])[0]
        _ = await waitUntil(timeout: 5) { netManager.jobs.first(where: { $0.id == recoverID })?.status == .failed }
        check(netManager.isPendingNetworkRetry(recoverID), "network recovery: transient failure queues pending retry")
        check(
            netManager.jobs.first(where: { $0.id == recoverID })?.bytesDownloaded == 320,
            "network recovery: failed job retains bytesDownloaded"
        )
        netManager.handleNetworkRestored()
        let recoveredDone = await waitUntil(timeout: 5) {
            netManager.jobs.first(where: { $0.id == recoverID })?.status == .completed
        }
        check(recoveredDone, "network recovery: handleNetworkRestored auto-retries and completes job")
        check(
            netManager.jobs.filter { $0.destinationURL == upgradeRoot.appendingPathComponent("net-recover.bin") }.count == 1
                && netManager.historyJobs.filter { $0.id == recoverID }.count == 1,
            "in-place retry: no duplicate .failed entry left in history"
        )
        check(
            netManager.jobs.first(where: { $0.id == recoverID })?.allowOverwrite == true,
            "in-place retry: sets allowOverwrite = true for non-P2P jobs"
        )

        // 2) Permanent failure does NOT auto-retry
        netEngine.enqueuePlan(
            forPath: upgradeRoot.appendingPathComponent("perm-fail.bin").path,
            outcomes: [
                .fail(Aria2EngineError.destinationExists),
                .complete(total: 500)
            ]
        )
        let permID = netManager.enqueue([
            DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/perm-fail.bin",
                name: "perm-fail.bin",
                isDirectory: false,
                expectedSize: 500,
                destinationURL: upgradeRoot.appendingPathComponent("perm-fail.bin"),
                allowOverwrite: false
            )
        ])[0]
        _ = await waitUntil(timeout: 5) { netManager.jobs.first(where: { $0.id == permID })?.status == .failed }
        check(!netManager.isPendingNetworkRetry(permID), "network recovery: permanent failure is NOT pending auto-retry")
        netManager.handleNetworkRestored()
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(
            netManager.jobs.first(where: { $0.id == permID })?.status == .failed
                && netEngine.attempts(forPath: upgradeRoot.appendingPathComponent("perm-fail.bin").path) == 1,
            "network recovery: permanent failure does NOT auto-retry on handleNetworkRestored"
        )

        // 3) Max auto-retry cap (3) + manual retry resets counter
        let capPath = upgradeRoot.appendingPathComponent("cap.bin")
        netEngine.enqueuePlan(
            forPath: capPath.path,
            outcomes: [
                .fail(URLError(.timedOut)),
                .fail(URLError(.networkConnectionLost)),
                .fail(Aria2EngineError.downloadFailed(6)),
                .fail(URLError(.cannotFindHost)),
                .complete(total: 800)
            ]
        )
        let capID = netManager.enqueue([
            DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://example.com/cap.bin",
                name: "cap.bin",
                isDirectory: false,
                expectedSize: 800,
                destinationURL: capPath,
                allowOverwrite: false
            )
        ])[0]
        for expectedAttempt in 1...3 {
            _ = await waitUntil(timeout: 5) {
                netManager.jobs.first(where: { $0.id == capID })?.status == .failed
                    && netEngine.attempts(forPath: capPath.path) == expectedAttempt
            }
            check(
                netManager.isPendingNetworkRetry(capID),
                "network recovery cap: failure #\(expectedAttempt) queued for auto-retry"
            )
            netManager.handleNetworkRestored()
            _ = await waitUntil(timeout: 5) {
                netEngine.attempts(forPath: capPath.path) == expectedAttempt + 1
            }
        }
        _ = await waitUntil(timeout: 5) {
            netManager.jobs.first(where: { $0.id == capID })?.status == .failed
                && netEngine.attempts(forPath: capPath.path) == 4
        }
        check(
            !netManager.isPendingNetworkRetry(capID)
                && netManager.networkAutoRetryCounts[capID] == DownloadManager.maxNetworkAutoRetries,
            "network recovery cap: stops auto-retrying after 3 auto-retries"
        )
        netManager.handleNetworkRestored()
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(
            netEngine.attempts(forPath: capPath.path) == 4,
            "network recovery cap: extra handleNetworkRestored does not exceed cap"
        )
        let manualCapRetryID = netManager.retry(jobID: capID)
        check(manualCapRetryID == capID, "manual retry after cap reuses same UUID")
        check(netManager.networkAutoRetryCounts[capID] == nil, "manual retry resets auto-retry counter")
        let capCompleted = await waitUntil(timeout: 5) {
            netManager.jobs.first(where: { $0.id == capID })?.status == .completed
        }
        check(capCompleted, "manual retry after cap succeeds")

        // 4) Torrent in-place retry sets torrentResume = true and reuses UUID
        let torrentDest = upgradeRoot.appendingPathComponent("in-place.iso")
        netTorrentEngine.enqueuePlan(
            forPath: torrentDest.path,
            outcomes: [
                .progressThenFail(bytes: 200, total: 1024, error: TorrentEngineError.downloadFailed(6)),
                .complete(total: 1024)
            ]
        )
        let torrentID = netManager.enqueue([
            DownloadRequest(
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(sampleTorrentMeta.infoHash)",
                name: "in-place.iso",
                isDirectory: false,
                expectedSize: 1024,
                destinationURL: torrentDest,
                allowOverwrite: false,
                torrent: sampleTorrentInfo,
                torrentData: Data("d4:infod4:name12:in-place.isoee".utf8)
            )
        ])[0]
        _ = await waitUntil(timeout: 5) {
            netManager.jobs.first(where: { $0.id == torrentID })?.status == .failed
        }
        let torrentRetryID = netManager.retry(jobID: torrentID)
        check(torrentRetryID == torrentID, "torrent in-place retry reuses same UUID")
        check(
            netManager.jobs.first(where: { $0.id == torrentID })?.metadata["torrentResume"] == "true",
            "torrent in-place retry sets torrentResume = true"
        )
        let torrentDone = await waitUntil(timeout: 5) {
            netManager.jobs.first(where: { $0.id == torrentID })?.status == .completed
        }
        check(torrentDone, "torrent in-place retry completes cleanly")

        // MARK: - Summary

        print("Временные каталоги теста:")
        print("  fixture: \(fixtureRoot.path)")
        print("  remote:  \(remoteRoot.path)")
        print("  cancel:  \(cancelRoot.path)")

        if failures == 0 {
            print("ИТОГ: все проверки пройдены")
        } else {
            print("ИТОГ: ошибок — \(failures)")
        }
        exit(failures == 0 ? 0 : 1)
    }
}

private final class SnapshotCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RcloneProgressSnapshot] = []

    var snapshots: [RcloneProgressSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ snapshot: RcloneProgressSnapshot) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }
}

@MainActor
private final class ScriptedDownloadEngine: DownloadEngine {
    enum Outcome {
        case complete(total: Int64)
        case fail(Error)
        case progressThenFail(bytes: Int64, total: Int64, error: Error)
    }

    let kind: DownloadEngineKind
    private var plans: [String: [Outcome]] = [:]
    private var attemptCounts: [String: Int] = [:]

    init(kind: DownloadEngineKind) {
        self.kind = kind
    }

    func enqueuePlan(forPath path: String, outcomes: [Outcome]) {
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
        let outcome = list.isEmpty ? Outcome.complete(total: job.expectedSize ?? 0) : list.removeFirst()
        plans[path] = list

        switch outcome {
        case .complete(let total):
            progress(DownloadEngineProgress(bytes: total, totalBytes: total))
        case .fail(let error):
            throw error
        case .progressThenFail(let bytes, let total, let error):
            progress(DownloadEngineProgress(bytes: bytes, totalBytes: total))
            throw error
        }
    }
}

private actor QueueSpacePeer: SpaceDownloadSession {
    nonisolated let downloadSpaceId = "test-space"
    var attempts = 0
    func downloadFile(itemId: String, destination: URL, expectedContentVersion: String?,
                      onProgress: @escaping @Sendable (SpaceFileDownloadEvent) -> Void) -> String? {
        guard expectedContentVersion == "v1" else { return nil }
        attempts += 1
        onProgress(.progress(attempts == 1 ? 17 : 23, 30))
        if attempts == 3 { onProgress(.completed("test")) }
        if attempts == 4 { onProgress(.failed) }
        return String(attempts)
    }
    func pauseDownload(transferId: String) {}
}
