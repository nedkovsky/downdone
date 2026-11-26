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
        let service = RcloneService(executableURL: URL(fileURLWithPath: executablePath))
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-history-\(UUID().uuidString).json")
        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            serviceProvider: { _ in service }
        )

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

        // MARK: - Real Yandex Disk downloads, queue and progress

        let remoteRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-download-remote-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)

        let remoteFiles: [(name: String, path: String, size: Int64)] = [
            ("IMG_5087.heic", "Загрузки/for egor/IMG_5087.heic", 2709831),
            ("IMG_5088.heic", "Загрузки/for egor/IMG_5088.heic", 2578967),
            ("IMG_5089.heic", "Загрузки/for egor/IMG_5089.heic", 2567620)
        ]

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

        let longRequest = DownloadRequest(
            accountID: "test",
            remoteName: "YD",
            sourcePath: "Загрузки/master_tseh_2026_4K.mov",
            name: "master_tseh_2026_4K.mov",
            isDirectory: false,
            expectedSize: 20952675801,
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
        check(retriedID != nil, "повтор отменённого задания создаёт новое выполнение")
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
        let failureDone = await waitUntil(timeout: 30) {
            manager.jobs.filter { failureIDs.contains($0.id) }.allSatisfy { $0.status.isTerminal }
        }
        let failedJob = manager.jobs.first(where: { $0.id == failureIDs[0] })
        let goodJob = manager.jobs.first(where: { $0.id == failureIDs[1] })
        check(failureDone && failedJob?.status == .failed, "ошибка одного задания фиксируется")
        check(goodJob?.status == .completed, "ошибка не блокирует следующее задание")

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
