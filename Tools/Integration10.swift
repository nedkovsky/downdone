import CryptoKit
import Foundation

/// Реальная интеграционная проверка этапа 10 на локальном контролируемом
/// пире: .torrent, magnet, выбор файлов, пауза/продолжение, отсутствие
/// раздачи после завершения и параллельная HTTP-загрузка.
@main
struct Integration10 {
    @MainActor
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 4 else {
            print("usage: integration-10 LAB HTTP_PORT HTTP_SHA256")
            exit(2)
        }
        let lab = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let httpPort = arguments[2]
        let httpSHA = arguments[3]
        let aria2 = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/DownDone.app/Contents/Helpers/aria2c")

        do {
            let store = TorrentSessionStore(root: lab.appendingPathComponent("store", isDirectory: true))
            let out = lab.appendingPathComponent("out", isDirectory: true)
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            let smallData = try Data(contentsOf: lab.appendingPathComponent("DownDoneSmall.torrent"))
            let small = try TorrentMetadataParser.parse(
                data: smallData,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            let smallPlan = try TorrentPathPolicy.makePlan(
                torrentName: small.controlName,
                controlName: small.controlName,
                rawFiles: small.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: small.isMultiFile
            )
            let smallInfo = TorrentJobInfo(
                metadata: small,
                selectedIndices: [1, 3],
                output: smallPlan.plan
            )

            // 1. .torrent + выбор части файлов.
            let smallParent = out.appendingPathComponent("SmallSelect", isDirectory: true)
            try FileManager.default.createDirectory(at: smallParent, withIntermediateDirectories: true)
            let smallOut = smallParent.appendingPathComponent(smallPlan.plan.rootName, isDirectory: true)
            let smallJob = DownloadJob(
                id: UUID(),
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(small.infoHash)",
                name: small.name,
                isDirectory: true,
                destinationURL: smallOut,
                expectedSize: smallInfo.selectedSize,
                allowOverwrite: false,
                torrent: smallInfo
            )
            try store.saveSource(smallJob.id, data: smallData)
            let smallEngine = TorrentDownloadEngine(
                locator: { aria2 },
                store: store,
                policy: .debugForTesting
            )
            try await smallEngine.download(job: smallJob) { _ in }
            try verifySelected(
                sourceRoot: lab.appendingPathComponent("small-seed", isDirectory: true)
                    .appendingPathComponent(small.controlName),
                destinationRoot: smallOut,
                info: smallInfo
            )
            print("ИТОГ 1: .torrent, выбраны файлы 1 и 3, размеры и SHA-256 совпали")

            // 2. Magnet: метаданные через aria2, затем полное скачивание.
            let hash = try String(
                contentsOf: lab.appendingPathComponent("DownDoneSmall.infohash"),
                encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let magnet = try TorrentMagnet.parse(
                "magnet:?xt=urn:btih:\(hash)&dn=DownDoneSmall&tr=http%3A%2F%2F127.0.0.1%3A6969%2Fannounce",
                policy: .debugForTesting
            )
            let service = TorrentMetadataService(
                locator: { aria2 },
                policy: .debugForTesting,
                workingRoot: { lab.appendingPathComponent("meta", isDirectory: true) }
            )
            let fetched = try await service.fetch(magnet: magnet, timeout: 30)
            guard fetched.metadata.infoHash == hash,
                  fetched.metadata.files.count == small.files.count,
                  !(fetched.metadata.sanitizedMagnet ?? "").contains("tr=") else {
                throw Failure("метаданные magnet не совпали")
            }
            let magnetPlan = try TorrentPathPolicy.makePlan(
                torrentName: fetched.metadata.controlName,
                controlName: fetched.metadata.controlName,
                rawFiles: fetched.metadata.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: fetched.metadata.isMultiFile
            )
            let magnetInfo = TorrentJobInfo(
                metadata: fetched.metadata,
                selectedIndices: fetched.metadata.files.map(\.index),
                output: magnetPlan.plan
            )
            let magnetParent = out.appendingPathComponent("Magnet", isDirectory: true)
            try FileManager.default.createDirectory(at: magnetParent, withIntermediateDirectories: true)
            let magnetOut = magnetParent.appendingPathComponent(magnetPlan.plan.rootName, isDirectory: true)
            let magnetJob = DownloadJob(
                id: UUID(),
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: fetched.metadata.sanitizedMagnet ?? "torrent:\(hash)",
                name: fetched.metadata.name,
                isDirectory: true,
                destinationURL: magnetOut,
                expectedSize: magnetInfo.selectedSize,
                allowOverwrite: false,
                torrent: magnetInfo
            )
            try store.saveSource(magnetJob.id, data: fetched.torrentData)
            let magnetEngine = TorrentDownloadEngine(
                locator: { aria2 },
                store: store,
                policy: .debugForTesting
            )
            try await magnetEngine.download(job: magnetJob) { _ in }
            try verifySelected(
                sourceRoot: lab.appendingPathComponent("small-seed", isDirectory: true)
                    .appendingPathComponent(fetched.metadata.controlName),
                destinationRoot: magnetOut,
                info: magnetInfo
            )
            print("ИТОГ 2: magnet, metadata-only → полное скачивание, SHA-256 совпали")

            // 3. Пауза, сохранение control-файла и продолжение новым движком.
            let bigData = try Data(contentsOf: lab.appendingPathComponent("DownDoneBig.torrent"))
            let big = try TorrentMetadataParser.parse(
                data: bigData,
                sourceKind: .torrentFile,
                policy: .debugForTesting
            )
            let bigPlan = try TorrentPathPolicy.makePlan(
                torrentName: big.controlName,
                controlName: big.controlName,
                rawFiles: big.files.map { ($0.pathComponents, $0.length) },
                isMultiFile: big.isMultiFile
            )
            let bigInfo = TorrentJobInfo(
                metadata: big,
                selectedIndices: big.files.map(\.index),
                output: bigPlan.plan
            )
            let bigParent = out.appendingPathComponent("Big", isDirectory: true)
            try FileManager.default.createDirectory(at: bigParent, withIntermediateDirectories: true)
            let bigOut = bigParent.appendingPathComponent(bigPlan.plan.rootName, isDirectory: true)
            let bigID = UUID()
            try store.saveSource(bigID, data: bigData)
            let bigJob = DownloadJob(
                id: bigID,
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(big.infoHash)",
                name: big.name,
                isDirectory: true,
                destinationURL: bigOut,
                expectedSize: bigInfo.selectedSize,
                allowOverwrite: false,
                torrent: bigInfo
            )
            let settings = SettingsBox(TorrentSettings(maxDownloadKBps: 120))
            let bigEngine = TorrentDownloadEngine(
                locator: { aria2 },
                store: store,
                settingsProvider: { settings.value },
                policy: .debugForTesting
            )
            let downloadTask = Task {
                try await bigEngine.download(job: bigJob) { _ in }
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            await bigEngine.pause(jobID: bigID)
            do {
                try await downloadTask.value
                throw Failure("пауза не остановила загрузку")
            } catch TorrentEngineError.pausedByUser {
                // ожидаемо
            }
            let control = bigParent.appendingPathComponent("\(bigPlan.plan.controlName).aria2")
            guard FileManager.default.fileExists(atPath: control.path) else {
                throw Failure("control-файл aria2 не сохранён после паузы")
            }

            settings.value = TorrentSettings()
            let resumeEngine = TorrentDownloadEngine(
                locator: { aria2 },
                store: store,
                settingsProvider: { settings.value },
                policy: .debugForTesting
            )
            var resumedJob = bigJob
            resumedJob.metadata["torrentResume"] = "true"
            try await resumeEngine.download(job: resumedJob) { _ in }
            try verifySelected(
                sourceRoot: lab.appendingPathComponent("big-seed", isDirectory: true)
                    .appendingPathComponent(big.controlName),
                destinationRoot: bigOut,
                info: bigInfo
            )
            guard !processExists(matching: bigParent.path) else {
                throw Failure("процесс aria2 остался после завершения")
            }
            print("ИТОГ 3: пауза → control-файл → продолжение новым движком; SHA-256 совпали; раздача остановлена")

            // 4. Параллельная HTTP-загрузка и торрент в общей очереди.
            let httpURL = URL(string: "http://127.0.0.1:\(httpPort)/file")!
            let httpDestination = out.appendingPathComponent("parallel-http.bin")
            let parallelParent = out.appendingPathComponent("Parallel", isDirectory: true)
            try FileManager.default.createDirectory(at: parallelParent, withIntermediateDirectories: true)
            let parallelTorrentOut = parallelParent.appendingPathComponent(smallPlan.plan.rootName, isDirectory: true)
            let parallelInfo = TorrentJobInfo(
                metadata: small,
                selectedIndices: small.files.map(\.index),
                output: smallPlan.plan
            )
            let history = DownloadHistoryStore(
                fileURL: lab.appendingPathComponent("integration-history.json")
            )
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: history,
                aria2Engine: Aria2DownloadEngine(
                    resolver: HTTPResolver(allowLoopbackForTesting: true),
                    allowLoopbackForTesting: true
                ),
                torrentEngine: TorrentDownloadEngine(
                    locator: { aria2 },
                    store: store,
                    policy: .debugForTesting
                ),
                torrentStore: store,
                maxConcurrentTorrentDownloads: 1,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let httpRequest = DownloadRequest(
                accountID: "http",
                remoteName: "",
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: httpURL.absoluteString,
                name: "parallel-http.bin",
                isDirectory: false,
                expectedSize: 4 * 1024 * 1024,
                destinationURL: httpDestination,
                allowOverwrite: true
            )
            let parallelRequest = DownloadRequest(
                accountID: "torrent",
                remoteName: "",
                providerID: .torrent,
                engineID: .torrent,
                resourceType: .torrent,
                sourcePath: "torrent:\(small.infoHash)",
                name: small.name,
                isDirectory: true,
                expectedSize: parallelInfo.selectedSize,
                destinationURL: parallelTorrentOut,
                allowOverwrite: false,
                torrent: parallelInfo,
                torrentData: smallData
            )
            _ = manager.enqueue([httpRequest, parallelRequest])
            var sawParallel = false
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                if manager.activeJobs.count >= 2 { sawParallel = true }
                if manager.jobs.allSatisfy({ $0.status.isTerminal }) { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard sawParallel else {
                throw Failure("обычная и торрент-загрузка не выполнялись параллельно")
            }
            guard manager.jobs.allSatisfy({ $0.status == .completed }) else {
                throw Failure("параллельные задания завершились не все")
            }
            guard try fileSHA256(httpDestination) == httpSHA else {
                throw Failure("SHA-256 HTTP-файла не совпал")
            }
            try verifySelected(
                sourceRoot: lab.appendingPathComponent("small-seed", isDirectory: true)
                    .appendingPathComponent(small.controlName),
                destinationRoot: parallelTorrentOut,
                info: parallelInfo
            )
            print("ИТОГ 4: обычная HTTP- и torrent-загрузка шли параллельно, обе завершены")

            print("ВСЕ ИНТЕГРАЦИОННЫЕ ПРОВЕРКИ ЭТАПА 10 ПРОЙДЕНЫ")
        } catch {
            print("ОШИБКА ИНТЕГРАЦИИ 10: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func verifySelected(
        sourceRoot: URL,
        destinationRoot: URL,
        info: TorrentJobInfo
    ) throws {
        for file in info.selectedFiles {
            guard let relative = info.output.relativePaths[file.index] else {
                throw Failure("нет пути для файла \(file.index)")
            }
            let source = sourceRoot.appendingPathComponent(file.displayPath)
            let relativeToRoot: String
            if relative == info.output.rootName {
                relativeToRoot = ""
            } else {
                relativeToRoot = String(relative.dropFirst(info.output.rootName.count + 1))
            }
            let destination = relativeToRoot.isEmpty
                ? destinationRoot
                : destinationRoot.appendingPathComponent(relativeToRoot)
            let sourceHash = try fileSHA256(source)
            let destinationHash = try fileSHA256(destination)
            guard sourceHash == destinationHash else {
                throw Failure("SHA-256 не совпал: \(file.displayPath)")
            }
        }
    }

    private static func fileSHA256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func processExists(matching pattern: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", pattern]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    @MainActor
    private final class SettingsBox {
        var value: TorrentSettings
        init(_ value: TorrentSettings) { self.value = value }
    }
}
