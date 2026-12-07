import CryptoKit
import Foundation

/// Проверки этапа 7A.4: OAuth B-1 (сериализация загрузок по аккаунту +
/// контролируемый однократный retry auth-ошибок), B-2 (периодический in-flight
/// checkpointing токенов + crash safety + защита поколений) и B-3 (exponential
/// preflight backoff + сброс + сохранение исходной ошибки в StorageBrowserViewModel).
@main
struct Verify7A4 {
    private static func credentials(_ token: String) -> CloudAccountCredentials {
        CloudAccountCredentials(tokenJSON: token, clientID: "cid", clientSecret: "csec", options: [:])
    }

    @MainActor
    static func main() async {
        let failureCounter = InMemoryCounter()

        let check: @Sendable (Bool, String) -> Void = { condition, label in
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failureCounter.bump() }
        }

        func waitUntil(
            timeout: TimeInterval = 10,
            pollNanos: UInt64 = 20_000_000,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: pollNanos)
            }
            return condition()
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-verify-7a4-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        } catch {
            print("FAIL: не удалось создать временный каталог: \(error)")
            exit(1)
        }
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        func writeExecutableScript(_ body: String, name: String) throws -> URL {
            let url = tempRoot.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        let expiredToken = #"{"access_token":"expired","refresh_token":"rt-expired","expiry":"2020-01-01T00:00:00Z"}"#
        let validV1 = #"{"access_token":"access_v1","refresh_token":"rt-v1","expiry":"2099-01-01T00:00:00Z"}"#
        let validV2 = #"{"access_token":"access_v2","refresh_token":"rt-v2","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenT0 = #"{"access_token":"at-0","refresh_token":"rt-0","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenT1 = #"{"access_token":"at-1","refresh_token":"rt-1","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenT2 = #"{"access_token":"at-2","refresh_token":"rt-2","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenReconnected = #"{"access_token":"at-reconn","refresh_token":"rt-reconn","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenOldGen = #"{"access_token":"at-old-gen","refresh_token":"rt-old-gen","expiry":"2099-01-01T00:00:00Z"}"#
        let tokenGhost = #"{"access_token":"at-ghost","refresh_token":"rt-ghost","expiry":"2099-01-01T00:00:00Z"}"#

        func makeProvider(
            outcome: PreflightOutcome,
            delayNanos: UInt64 = 10_000_000,
            calls: InMemoryCounter? = nil
        ) -> @Sendable (UUID, CloudAccountCredentials) async -> PreflightOutcome {
            { _, _ in
                calls?.bump()
                if delayNanos > 0 {
                    try? await Task.sleep(nanoseconds: delayNanos)
                }
                return outcome
            }
        }

        // =====================================================================
        // B-1.1: Per-account rclone download serialization (DownloadManager)
        // =====================================================================
        print("— B-1.1. Сериализация .rclone-загрузок по accountID (DownloadManager)")
        do {
            let mockEngine = MockRcloneSerializationEngine(jobDurationNanos: 180_000_000)
            let historyURL = tempRoot.appendingPathComponent("history-b1.json")
            let manager = DownloadManager(
                maxConcurrentDownloads: 3,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                rcloneEngine: mockEngine,
                serviceProvider: { _ in throw AccountError.rcloneUnavailable }
            )

            let destDir = tempRoot.appendingPathComponent("dest-b1", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

            let reqA1 = DownloadRequest(
                accountID: "app:account-A",
                remoteName: "OD_A",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "a1.bin",
                name: "a1.bin",
                isDirectory: false,
                expectedSize: 100,
                destinationURL: destDir.appendingPathComponent("a1.bin"),
                allowOverwrite: true
            )
            let reqA2 = DownloadRequest(
                accountID: "app:account-A",
                remoteName: "OD_A",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "a2.bin",
                name: "a2.bin",
                isDirectory: false,
                expectedSize: 100,
                destinationURL: destDir.appendingPathComponent("a2.bin"),
                allowOverwrite: true
            )
            let reqB1 = DownloadRequest(
                accountID: "app:account-B",
                remoteName: "OD_B",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "b1.bin",
                name: "b1.bin",
                isDirectory: false,
                expectedSize: 100,
                destinationURL: destDir.appendingPathComponent("b1.bin"),
                allowOverwrite: true
            )

            let ids = manager.enqueue([reqA1, reqA2, reqB1])
            check(ids.count == 3, "Все 3 задания поставлены в очередь")

            let finished = await waitUntil(timeout: 10) {
                ids.allSatisfy { id in
                    manager.jobs.first(where: { $0.id == id })?.status.isTerminal == true
                }
            }
            check(finished, "Все 3 задания завершились")
            check(
                ids.allSatisfy { id in manager.jobs.first(where: { $0.id == id })?.status == .completed },
                "Все 3 задания завершились со статусом .completed"
            )
            check(
                mockEngine.maxActive(for: "app:account-A") == 1,
                "Аккаунт A: максимум 1 одновременная .rclone-загрузка (строгая сериализация)"
            )
            check(
                mockEngine.maxActive(for: "app:account-B") == 1,
                "Аккаунт B: выполнена 1 загрузка"
            )
            check(
                mockEngine.maxTotalActive >= 2,
                "Аккаунты A и B выполнялись параллельно (maxTotalActive=\(mockEngine.maxTotalActive) >= 2)"
            )
        } catch {
            check(false, "B-1.1: неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-1.2a/b/c: CloudCredentialCoordinator.beginOperation(forceRefreshIfVersion:)
        // =====================================================================
        print("— B-1.2a. forceRefreshIfVersion: устаревшая версия уже заменена другим коммитом")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .refreshed(validV2), calls: counter)
            )
            let appID = UUID()

            let op1 = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1))
            let op2 = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1))
            check(op1.version == 1 && op2.version == 1, "op1 и op2 стартовали с v1")

            await coordinator.endOperation(op2, refreshedToken: validV2)
            let retried = try await coordinator.beginOperation(
                appAccountID: appID,
                initial: credentials(validV1),
                forceRefreshIfVersion: 1
            )
            check(retried.version == 2, "forceRefreshIfVersion(1) сразу вернул v2")
            check(retried.credentials.tokenJSON == validV2, "Выдан актуальный токен v2")
            check(counter.count == 0, "refreshProvider не вызывался (версия уже обновилась)")
        } catch {
            check(false, "B-1.2a: неожиданная ошибка \(error)")
        }

        print("— B-1.2b. forceRefreshIfVersion: принудительный single-flight refresh при совпадении версии")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .refreshed(validV2), delayNanos: 60_000_000, calls: counter)
            )
            let appID = UUID()

            let op1 = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1))
            check(op1.version == 1, "Токен v1 с будущим expiry выдан без preflight")
            check(counter.count == 0, "Preflight не запускался для валидного токена")

            // Два одновременных принудительных запроса с failedVersion == 1 -> один single-flight refresh.
            let leases = try await withThrowingTaskGroup(of: CloudCredentialCoordinator.Lease.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        try await coordinator.beginOperation(
                            appAccountID: appID,
                            initial: credentials(validV1),
                            forceRefreshIfVersion: 1
                        )
                    }
                }
                var results: [CloudCredentialCoordinator.Lease] = []
                for try await lease in group {
                    results.append(lease)
                }
                return results
            }
            check(counter.count == 1, "Выполнен ровно один single-flight refreshProvider")
            check(leases.allSatisfy { $0.version == 2 && $0.credentials.tokenJSON == validV2 }, "Оба вызова получили обновлённый v2")
            check((try? store.readToken(for: appID))?.contains("rt-v2") == true, "Обновлённый токен сохранён в store")
        } catch {
            check(false, "B-1.2b: неожиданная ошибка \(error)")
        }

        print("— B-1.2c. forceRefreshIfVersion: отказ .invalidGrant закрывается fail-closed")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.invalidGrant), delayNanos: 10_000_000, calls: counter)
            )
            let appID = UUID()

            _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1))
            do {
                _ = try await coordinator.beginOperation(
                    appAccountID: appID,
                    initial: credentials(validV1),
                    forceRefreshIfVersion: 1
                )
                check(false, "Ожидался fail-closed CloudCredentialUnavailableError(.invalidGrant)")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == .invalidGrant, "Ошибка классифицирована как .invalidGrant")
            }
            check(counter.count == 1, "Ровно одна попытка принудительного preflight")
            check((try? store.readToken(for: appID)) == nil, "Store не повреждён отказом")
        } catch {
            check(false, "B-1.2c: неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-1.2d/e/f: RcloneDownloadEngine 1-time auth retry
        // =====================================================================
        print("— B-1.2d. RcloneDownloadEngine: 401 на попытке 1 -> успех на попытке 2")
        do {
            let destDir = tempRoot.appendingPathComponent("engine-retry-ok", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let stateFile = tempRoot.appendingPathComponent("engine-ok-count.txt")
            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                COUNT=0
                if [ -f "\(stateFile.path)" ]; then
                    COUNT=$(cat "\(stateFile.path)")
                fi
                COUNT=$((COUNT + 1))
                echo "$COUNT" > "\(stateFile.path)"
                if [ "$COUNT" -eq 1 ]; then
                    echo "couldn't fetch token: 401 Unauthorized" >&2
                    exit 1
                fi
                printf 'downloaded-ok' > "$3"
                exit 0
                """,
                name: "mock-rclone-retry-ok.sh"
            )

            let recorder = ProviderCallRecorder()
            let engine = RcloneDownloadEngine { accountID, failedVersion in
                let callNumber = recorder.record(accountID: accountID, failedVersion: failedVersion)
                let version: UInt64 = (callNumber == 1) ? 1 : 2
                return (RcloneService(executableURL: mockScript), version)
            }

            let targetURL = destDir.appendingPathComponent("sample.bin")
            let job = DownloadJob(
                accountID: "app:retry-ok",
                remoteName: "OD_Test",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "sample.bin",
                name: "sample.bin",
                isDirectory: false,
                destinationURL: targetURL,
                expectedSize: 13,
                allowOverwrite: false
            )

            try await engine.download(job: job, progress: { _ in })
            let calls = recorder.snapshot()
            check(calls.count == 2, "RcloneDownloadEngine вызвал provider ровно 2 раза")
            check(calls.first?.failedVersion == nil, "Попытка 1: failedVersion == nil")
            check(calls.last?.failedVersion == 1, "Попытка 2: передан failedVersion == 1")
            check((try? String(contentsOf: targetURL, encoding: .utf8)) == "downloaded-ok", "Выходной файл записан после retry")
        } catch {
            check(false, "B-1.2d: неожиданная ошибка \(error)")
        }

        print("— B-1.2e. RcloneDownloadEngine: обе попытки 401 -> строго не более 1 повтора")
        do {
            let destDir = tempRoot.appendingPathComponent("engine-retry-fail", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                echo "couldn't fetch token: 401 Unauthorized" >&2
                exit 1
                """,
                name: "mock-rclone-always-401.sh"
            )

            let recorder = ProviderCallRecorder()
            let engine = RcloneDownloadEngine { accountID, failedVersion in
                let callNumber = recorder.record(accountID: accountID, failedVersion: failedVersion)
                return (RcloneService(executableURL: mockScript), UInt64(callNumber))
            }

            let targetURL = destDir.appendingPathComponent("fail401.bin")
            let job = DownloadJob(
                accountID: "app:retry-fail",
                remoteName: "OD_Test",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "fail401.bin",
                name: "fail401.bin",
                isDirectory: false,
                destinationURL: targetURL,
                expectedSize: 10,
                allowOverwrite: false
            )

            do {
                try await engine.download(job: job, progress: { _ in })
                check(false, "download() должен завершиться ошибкой при повторном 401")
            } catch let error as DownloadEngineError {
                if case .rcloneFailed = error {
                    check(true, "Вернулась ошибка DownloadEngineError.rcloneFailed")
                } else {
                    check(false, "Ожидалась DownloadEngineError.rcloneFailed, получено \(error)")
                }
            }
            let calls = recorder.snapshot()
            check(calls.count == 2, "Строго 2 вызова provider (1 повтор, без бесконечного цикла)")
            check(calls.map(\.failedVersion) == [nil, 1], "История failedVersion: [nil, 1]")
        } catch {
            check(false, "B-1.2e: неожиданная ошибка \(error)")
        }

        print("— B-1.2f. RcloneDownloadEngine: non-auth ошибка (404) -> без повтора")
        do {
            let destDir = tempRoot.appendingPathComponent("engine-no-retry", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                echo "404 not found" >&2
                exit 1
                """,
                name: "mock-rclone-404.sh"
            )

            let recorder = ProviderCallRecorder()
            let engine = RcloneDownloadEngine { accountID, failedVersion in
                _ = recorder.record(accountID: accountID, failedVersion: failedVersion)
                return (RcloneService(executableURL: mockScript), 1)
            }

            let targetURL = destDir.appendingPathComponent("missing.bin")
            let job = DownloadJob(
                accountID: "app:no-retry",
                remoteName: "OD_Test",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "missing.bin",
                name: "missing.bin",
                isDirectory: false,
                destinationURL: targetURL,
                expectedSize: 10,
                allowOverwrite: false
            )

            do {
                try await engine.download(job: job, progress: { _ in })
                check(false, "download() должен завершиться ошибкой 404")
            } catch let error as DownloadEngineError {
                if case .rcloneFailed = error {
                    check(true, "Не-auth ошибка завершилась DownloadEngineError.rcloneFailed")
                } else {
                    check(false, "Ожидалась DownloadEngineError.rcloneFailed, получено \(error)")
                }
            }
            check(recorder.snapshot().count == 1, "Для non-auth ошибки (404) retry не выполняется (providerCalls == 1)")
        } catch {
            check(false, "B-1.2f: неожиданная ошибка \(error)")
        }

        print("— B-1.2h. RcloneDownloadEngine: exit 0 with size mismatch or missing file is rejected and cleans orphan partials")
        do {
            let destDir = tempRoot.appendingPathComponent("engine-size-mismatch", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let orphanPart = destDir.appendingPathComponent("truncated.bin.abcd1234.downdone.part")
            try Data("orphan".utf8).write(to: orphanPart)

            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                printf '0123456789' > "$3"
                exit 0
                """,
                name: "mock-rclone-truncated.sh"
            )

            let engine = RcloneDownloadEngine { _ in
                RcloneService(executableURL: mockScript)
            }

            let targetURL = destDir.appendingPathComponent("truncated.bin")
            let job = DownloadJob(
                accountID: "app:size-mismatch",
                remoteName: "OD_Test",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "truncated.bin",
                name: "truncated.bin",
                isDirectory: false,
                destinationURL: targetURL,
                expectedSize: 100,
                allowOverwrite: false
            )

            do {
                try await engine.download(job: job, progress: { _ in })
                check(false, "download() must reject size mismatch even when rclone exits 0")
            } catch let error as DownloadEngineError {
                if case .rcloneFailed(let message) = error {
                    check(message.contains("100") && message.contains("10"), "Size mismatch error reports expected 100 and actual 10")
                } else {
                    check(false, "Expected DownloadEngineError.rcloneFailed, got \(error)")
                }
            }
            check(!FileManager.default.fileExists(atPath: orphanPart.path), "Orphaned .downdone.part file was cleaned up")
        } catch {
            check(false, "B-1.2h: unexpected error \(error)")
        }

        print("— B-1.2i. RcloneDownloadEngine: folder pause throws pausedByUser, preserves files, and resumes")
        do {
            let destDir = tempRoot.appendingPathComponent("engine-folder-pause", isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let folderDest = destDir.appendingPathComponent("MyFolder", isDirectory: true)
            let startedFlag = tempRoot.appendingPathComponent("folder-started.flag")
            let stateFile = tempRoot.appendingPathComponent("folder-pause-count.txt")

            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                COUNT=0
                if [ -f "\(stateFile.path)" ]; then
                    COUNT=$(cat "\(stateFile.path)")
                fi
                COUNT=$((COUNT + 1))
                echo "$COUNT" > "\(stateFile.path)"
                mkdir -p "$3"
                if [ "$COUNT" -eq 1 ]; then
                    printf 'completed-file' > "$3/first.txt"
                    touch "\(startedFlag.path)"
                    sleep 10
                    exit 0
                fi
                printf 'remaining-file' > "$3/second.txt"
                exit 0
                """,
                name: "mock-rclone-folder-pause.sh"
            )

            let engine = RcloneDownloadEngine { _ in
                RcloneService(executableURL: mockScript)
            }

            let folderJob = DownloadJob(
                accountID: "app:folder-pause",
                remoteName: "OD_Test",
                providerID: .oneDrive,
                engineID: .rclone,
                sourcePath: "MyFolder",
                name: "MyFolder",
                isDirectory: true,
                destinationURL: folderDest,
                expectedSize: nil,
                allowOverwrite: false
            )

            let downloadTask = Task {
                try await engine.download(job: folderJob, progress: { _ in })
            }

            let started = await waitUntil(timeout: 5) {
                FileManager.default.fileExists(atPath: startedFlag.path)
            }
            check(started, "Folder mock rclone started and wrote first.txt")

            await engine.pause(jobID: folderJob.id)

            do {
                try await downloadTask.value
                check(false, "Paused folder download must throw DownloadEngineError.pausedByUser")
            } catch DownloadEngineError.pausedByUser {
                check(true, "Folder pause threw DownloadEngineError.pausedByUser")
            } catch {
                check(false, "Expected DownloadEngineError.pausedByUser, got \(error)")
            }

            check(
                (try? String(contentsOf: folderDest.appendingPathComponent("first.txt"), encoding: .utf8)) == "completed-file",
                "Already-copied file inside paused folder is preserved on disk"
            )

            try await engine.download(job: folderJob, progress: { _ in })
            check(
                (try? String(contentsOf: folderDest.appendingPathComponent("first.txt"), encoding: .utf8)) == "completed-file",
                "First file remains intact after folder resume"
            )
            check(
                (try? String(contentsOf: folderDest.appendingPathComponent("second.txt"), encoding: .utf8)) == "remaining-file",
                "Remaining file copied after folder resume"
            )
        } catch {
            check(false, "B-1.2i: unexpected error \(error)")
        }

        // =====================================================================
        // B-1.2j/k/l/m: Single-file loopback rclone serve http + aria2c bridge
        // =====================================================================
        do {
            let repoRootURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let bundledRcloneFallback = repoRootURL.appendingPathComponent("dist/DownDone.app/Contents/Helpers/rclone")
            let bundledAria2Fallback = repoRootURL.appendingPathComponent("dist/DownDone.app/Contents/Helpers/aria2c")

            let rcloneURL = RcloneLocator.currentExecutableURL()
                ?? RcloneLocator.candidates(customPath: nil).first.map { URL(fileURLWithPath: $0) }
                ?? (FileManager.default.isExecutableFile(atPath: bundledRcloneFallback.path) ? bundledRcloneFallback : nil)
            let aria2URL = Aria2Locator.currentExecutableURL()
                ?? Aria2Locator.candidates(customPath: nil).first.map { URL(fileURLWithPath: $0) }
                ?? (FileManager.default.isExecutableFile(atPath: bundledAria2Fallback.path) ? bundledAria2Fallback : nil)

            guard let rcloneURL, let aria2URL else {
                check(false, "B-1.2j..l: bundled or system rclone and aria2c must be available")
                exit(1)
            }

            let serveRoot = tempRoot.appendingPathComponent("local-serve-root", isDirectory: true)
            let bucketDir = serveRoot.appendingPathComponent("bucket", isDirectory: true)
            try FileManager.default.createDirectory(at: bucketDir, withIntermediateDirectories: true)

            let originalCwd = FileManager.default.currentDirectoryPath
            _ = FileManager.default.changeCurrentDirectoryPath(serveRoot.path)
            defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCwd) }

            let localConfigURL = tempRoot.appendingPathComponent("local-serve.conf")
            try Data("[LocalServe]\ntype = local\n".utf8).write(to: localConfigURL)

            let localConfigWrapper = try writeExecutableScript(
                """
                #!/bin/sh
                exec "\(rcloneURL.path)" --config "\(localConfigURL.path)" "$@"
                """,
                name: "rclone-local-serve.sh"
            )

            func makeBytes(count: Int, seed: UInt8) -> Data {
                var data = Data(count: count)
                data.withUnsafeMutableBytes { rawBuffer in
                    guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<count {
                        ptr[i] = UInt8((i &* 131 &+ Int(seed)) % 251)
                    }
                }
                return data
            }

            func sha256Hex(of fileURL: URL) -> String? {
                guard let data = try? Data(contentsOf: fileURL) else { return nil }
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }

            // B-1.2j: Single file download via rclone serve http + aria2c
            print("— B-1.2j. RcloneDownloadEngine: single file via rclone serve http + aria2c (SHA-256 + cleanup)")
            do {
                let specialName = "bridge [1] #test?.bin"
                let payloadJ = makeBytes(count: 1_500_000, seed: 17)
                let expectedSHAJ = SHA256.hash(data: payloadJ).map { String(format: "%02x", $0) }.joined()
                try payloadJ.write(to: bucketDir.appendingPathComponent(specialName))
                try Data("do-not-serve".utf8).write(to: bucketDir.appendingPathComponent("sibling-secret.bin"))

                let destDirJ = tempRoot.appendingPathComponent("bridge-dest-j", isDirectory: true)
                try FileManager.default.createDirectory(at: destDirJ, withIntermediateDirectories: true)
                let destURLJ = destDirJ.appendingPathComponent(specialName)

                let engineJ = RcloneDownloadEngine(
                    serviceProvider: { _ in RcloneService(executableURL: localConfigWrapper) },
                    aria2Locator: { aria2URL },
                    resumableSingleFileThreshold: 1
                )
                let jobJ = DownloadJob(
                    accountID: "local:serve-j",
                    remoteName: "LocalServe",
                    providerID: .yandexDisk,
                    engineID: .rclone,
                    sourcePath: "bucket/\(specialName)",
                    name: specialName,
                    isDirectory: false,
                    destinationURL: destURLJ,
                    expectedSize: Int64(payloadJ.count),
                    allowOverwrite: false
                )

                var snapshotsJ: [DownloadEngineProgress] = []
                try await engineJ.download(job: jobJ) { snap in
                    snapshotsJ.append(snap)
                }

                let stateJ = URL(fileURLWithPath: destURLJ.path + ".aria2")
                let sidecarJ = destDirJ.appendingPathComponent(".\(specialName).downdone-rclone-http.json")
                check(sha256Hex(of: destURLJ) == expectedSHAJ, "B-1.2j: SHA-256 matches source payload exactly")
                check(
                    snapshotsJ.contains(where: { $0.bytes > 0 && $0.totalBytes == Int64(payloadJ.count) }),
                    "B-1.2j: progress snapshots reported downloaded bytes and expected total"
                )
                check(!FileManager.default.fileExists(atPath: stateJ.path), "B-1.2j: .aria2 control file cleaned up")
                check(!FileManager.default.fileExists(atPath: sidecarJ.path), "B-1.2j: sidecar JSON cleaned up")
            } catch {
                check(false, "B-1.2j: unexpected error \(error)")
            }

            // B-1.2k: Pause/resume via rclone serve http + aria2c preserves partial + resumes
            print("— B-1.2k. RcloneDownloadEngine: single file pause + resume preserves partial bytes and completes with exact SHA-256")
            var savedAria2ControlData: Data?
            var payloadK = Data()
            var expectedSHAK = ""
            do {
                let fileNameK = "pause-resume.bin"
                payloadK = makeBytes(count: 6 * 1024 * 1024, seed: 43)
                expectedSHAK = SHA256.hash(data: payloadK).map { String(format: "%02x", $0) }.joined()
                try payloadK.write(to: bucketDir.appendingPathComponent(fileNameK))

                let destDirK = tempRoot.appendingPathComponent("bridge-dest-k", isDirectory: true)
                try FileManager.default.createDirectory(at: destDirK, withIntermediateDirectories: true)
                let destURLK = destDirK.appendingPathComponent(fileNameK)
                let stateK = URL(fileURLWithPath: destURLK.path + ".aria2")
                let sidecarK = destDirK.appendingPathComponent(".\(fileNameK).downdone-rclone-http.json")

                let throttledRun1Wrapper = try writeExecutableScript(
                    """
                    #!/bin/sh
                    exec "\(rcloneURL.path)" --config "\(localConfigURL.path)" --bwlimit 512k "$@"
                    """,
                    name: "rclone-local-bwlimit-512k.sh"
                )
                let throttledRun2Wrapper = try writeExecutableScript(
                    """
                    #!/bin/sh
                    exec "\(rcloneURL.path)" --config "\(localConfigURL.path)" --bwlimit 2M "$@"
                    """,
                    name: "rclone-local-bwlimit-2m.sh"
                )

                let runCounter = InMemoryCounter()
                let engineK = RcloneDownloadEngine(
                    serviceProvider: { _ in
                        let idx = runCounter.count
                        runCounter.bump()
                        let bin = idx == 0 ? throttledRun1Wrapper : throttledRun2Wrapper
                        return RcloneService(executableURL: bin)
                    },
                    aria2Locator: { aria2URL },
                    resumableSingleFileThreshold: 1
                )
                let jobK = DownloadJob(
                    accountID: "local:serve-k",
                    remoteName: "LocalServe",
                    providerID: .yandexDisk,
                    engineID: .rclone,
                    sourcePath: "bucket/\(fileNameK)",
                    name: fileNameK,
                    isDirectory: false,
                    destinationURL: destURLK,
                    expectedSize: Int64(payloadK.count),
                    allowOverwrite: false
                )

                var snapshots1: [DownloadEngineProgress] = []
                let downloadTask1 = Task {
                    try await engineK.download(job: jobK) { snap in
                        snapshots1.append(snap)
                    }
                }

                let reachedThreshold = await waitUntil(timeout: 20) {
                    (snapshots1.last?.bytes ?? 0) >= 1_200_000
                        && FileManager.default.fileExists(atPath: stateK.path)
                }
                check(reachedThreshold, "B-1.2k: download transferred >=1.2 MB and created .aria2 control file")

                await engineK.pause(jobID: jobK.id)

                do {
                    try await downloadTask1.value
                    check(false, "B-1.2k: paused download must throw DownloadEngineError.pausedByUser")
                } catch DownloadEngineError.pausedByUser {
                    check(true, "B-1.2k: pause threw DownloadEngineError.pausedByUser")
                } catch {
                    check(false, "B-1.2k: expected pausedByUser, got \(error)")
                }

                let pausedBytes = snapshots1.last?.bytes ?? 0
                check(pausedBytes >= 1_200_000, "B-1.2k: recorded paused progress bytes=\(pausedBytes)")
                check(FileManager.default.fileExists(atPath: destURLK.path), "B-1.2k: partial file preserved after pause")
                check(FileManager.default.fileExists(atPath: stateK.path), "B-1.2k: .aria2 file preserved after pause")
                check(
                    (try? stateK.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true,
                    "B-1.2k: .aria2 file hidden from Finder (UF_HIDDEN)"
                )
                let sidecarAttrs = try? FileManager.default.attributesOfItem(atPath: sidecarK.path)
                let sidecarMode = (sidecarAttrs?[.posixPermissions] as? NSNumber)?.intValue
                check(sidecarMode == 0o600, "B-1.2k: sidecar JSON has 0600 permissions")

                savedAria2ControlData = try? Data(contentsOf: stateK)

                // Resume same job
                var snapshots2: [DownloadEngineProgress] = []
                try await engineK.download(job: jobK) { snap in
                    snapshots2.append(snap)
                }

                let firstResumedBytes = snapshots2.first(where: { $0.bytes > 0 })?.bytes ?? 0
                check(
                    firstResumedBytes >= pausedBytes,
                    "B-1.2k: resumed download picked up from existing bytes (first=\(firstResumedBytes) >= paused=\(pausedBytes))"
                )
                check(sha256Hex(of: destURLK) == expectedSHAK, "B-1.2k: SHA-256 after pause/resume matches source payload")
                check(!FileManager.default.fileExists(atPath: stateK.path), "B-1.2k: .aria2 removed after completion")
                check(!FileManager.default.fileExists(atPath: sidecarK.path), "B-1.2k: sidecar removed after completion")
            } catch {
                check(false, "B-1.2k: unexpected error \(error)")
            }

            // B-1.2l: Orphaned .aria2 with missing visible file is cleaned and downloaded cleanly without sparse corruption
            print("— B-1.2l. RcloneDownloadEngine: orphaned .aria2 with missing destination is cleaned (no sparse zero-holes)")
            do {
                let fileNameL = "pause-resume.bin"
                let destDirL = tempRoot.appendingPathComponent("bridge-dest-l", isDirectory: true)
                try FileManager.default.createDirectory(at: destDirL, withIntermediateDirectories: true)
                let destURLL = destDirL.appendingPathComponent(fileNameL)
                let orphanStateL = URL(fileURLWithPath: destURLL.path + ".aria2")
                let staleSidecarL = destDirL.appendingPathComponent(".\(fileNameL).downdone-rclone-http.json")

                if let controlData = savedAria2ControlData, !controlData.isEmpty {
                    try controlData.write(to: orphanStateL)
                } else {
                    try Data(repeating: 0xAA, count: 1024).write(to: orphanStateL)
                }
                try Data(#"{"identity":"stale"}"#.utf8).write(to: staleSidecarL)
                check(!FileManager.default.fileExists(atPath: destURLL.path), "B-1.2l: visible destination file is absent before download")

                let engineL = RcloneDownloadEngine(
                    serviceProvider: { _ in RcloneService(executableURL: localConfigWrapper) },
                    aria2Locator: { aria2URL },
                    resumableSingleFileThreshold: 1
                )
                let jobL = DownloadJob(
                    accountID: "local:serve-l",
                    remoteName: "LocalServe",
                    providerID: .yandexDisk,
                    engineID: .rclone,
                    sourcePath: "bucket/\(fileNameL)",
                    name: fileNameL,
                    isDirectory: false,
                    destinationURL: destURLL,
                    expectedSize: Int64(payloadK.count),
                    allowOverwrite: false
                )

                try await engineL.download(job: jobL) { _ in }

                check(sha256Hex(of: destURLL) == expectedSHAK, "B-1.2l: SHA-256 matches exact source (no sparse corruption from orphan .aria2)")
                check(!FileManager.default.fileExists(atPath: orphanStateL.path), "B-1.2l: .aria2 cleaned up after completion")
                check(!FileManager.default.fileExists(atPath: staleSidecarL.path), "B-1.2l: sidecar cleaned up after completion")

                // Sidecar mismatch with existing partial + .aria2 and allowOverwrite: false must reject
                let conflictDest = destDirL.appendingPathComponent("mismatch.bin")
                let conflictState = URL(fileURLWithPath: conflictDest.path + ".aria2")
                let conflictSidecar = destDirL.appendingPathComponent(".mismatch.bin.downdone-rclone-http.json")
                try Data("partial-from-other".utf8).write(to: conflictDest)
                try Data("state".utf8).write(to: conflictState)
                try Data(#"{"identity":"different-source"}"#.utf8).write(to: conflictSidecar)

                let conflictJob = DownloadJob(
                    accountID: "local:serve-l",
                    remoteName: "LocalServe",
                    providerID: .yandexDisk,
                    engineID: .rclone,
                    sourcePath: "bucket/\(fileNameL)",
                    name: "mismatch.bin",
                    isDirectory: false,
                    destinationURL: conflictDest,
                    expectedSize: Int64(payloadK.count),
                    allowOverwrite: false
                )
                do {
                    try await engineL.download(job: conflictJob) { _ in }
                    check(false, "B-1.2l: mismatched partial sidecar must fail when allowOverwrite=false")
                } catch DownloadEngineError.rcloneFailed {
                    check(true, "B-1.2l: mismatched partial sidecar rejected cleanly")
                }
                check(
                    (try? String(contentsOf: conflictDest, encoding: .utf8)) == "partial-from-other",
                    "B-1.2l: existing file untouched after mismatch rejection"
                )
            } catch {
                check(false, "B-1.2l: unexpected error \(error)")
            }

            // B-1.2m: supportsSingleFileResume(for:) eligibility matrix
            print("— B-1.2m. RcloneDownloadEngine.supportsSingleFileResume(for:) matrix")
            do {
                let dummyDest = tempRoot.appendingPathComponent("matrix-dest.bin")
                func makeResumeCandidate(
                    remoteName: String = "YD",
                    sourcePath: String = "folder/movie.mkv",
                    isDirectory: Bool = false,
                    expectedSize: Int64? = 1024 * 1024
                ) -> DownloadJob {
                    DownloadJob(
                        accountID: "app:matrix",
                        remoteName: remoteName,
                        providerID: .yandexDisk,
                        engineID: .rclone,
                        sourcePath: sourcePath,
                        name: "movie.mkv",
                        isDirectory: isDirectory,
                        destinationURL: dummyDest,
                        expectedSize: expectedSize,
                        allowOverwrite: false
                    )
                }

                check(
                    RcloneDownloadEngine.supportsSingleFileResume(for: makeResumeCandidate(), aria2Available: true),
                    "B-1.2m: remote single file >= 1 MiB -> true"
                )
                check(
                    RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(remoteName: "YD:", sourcePath: "movie.mkv", expectedSize: 5 * 1024 * 1024),
                        aria2Available: true
                    ),
                    "B-1.2m: root-level remote single file >= 1 MiB -> true"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(isDirectory: true, expectedSize: 10 * 1024 * 1024),
                        aria2Available: true
                    ),
                    "B-1.2m: directory -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(expectedSize: 1024 * 1024 - 1),
                        aria2Available: true
                    ),
                    "B-1.2m: file < 1 MiB -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(expectedSize: nil),
                        aria2Available: true
                    ),
                    "B-1.2m: unknown size (nil) -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(expectedSize: -1),
                        aria2Available: true
                    ),
                    "B-1.2m: negative size (-1) -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(expectedSize: 0),
                        aria2Available: true
                    ),
                    "B-1.2m: zero size (0) -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(remoteName: ""),
                        aria2Available: true
                    ),
                    "B-1.2m: empty remoteName -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(remoteName: "   "),
                        aria2Available: true
                    ),
                    "B-1.2m: whitespace remoteName -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(),
                        aria2Available: false
                    ),
                    "B-1.2m: aria2Available=false -> false"
                )
                check(
                    !RcloneDownloadEngine.supportsSingleFileResume(
                        for: makeResumeCandidate(sourcePath: "../secret.bin"),
                        aria2Available: true
                    ),
                    "B-1.2m: traversal sourcePath -> false"
                )
            }

            // B-1.2n: 1-time auth retry on serve http early exit + loopback fallback to copyto
            print("— B-1.2n. RcloneDownloadEngine: 401 on serve http startup triggers 1-time lease refresh and succeeds")
            do {
                let fileNameN = "bridge [1] #test?.bin"
                let expectedSHAN = sha256Hex(of: bucketDir.appendingPathComponent(fileNameN))
                let destDirN = tempRoot.appendingPathComponent("bridge-dest-n", isDirectory: true)
                try FileManager.default.createDirectory(at: destDirN, withIntermediateDirectories: true)
                let destURLN = destDirN.appendingPathComponent(fileNameN)
                let countFileN = tempRoot.appendingPathComponent("serve-401-count.txt")

                let serveAuthRetryWrapper = try writeExecutableScript(
                    """
                    #!/bin/sh
                    COUNT=0
                    if [ -f "\(countFileN.path)" ]; then
                        COUNT=$(cat "\(countFileN.path)")
                    fi
                    COUNT=$((COUNT + 1))
                    echo "$COUNT" > "\(countFileN.path)"
                    if [ "$COUNT" -eq 1 ]; then
                        echo "couldn't fetch token: 401 Unauthorized" >&2
                        exit 1
                    fi
                    exec "\(rcloneURL.path)" --config "\(localConfigURL.path)" "$@"
                    """,
                    name: "rclone-serve-401-once.sh"
                )

                let recorderN = ProviderCallRecorder()
                let engineN = RcloneDownloadEngine(
                    leaseAwareServiceProvider: { accountID, failedVersion in
                        let call = recorderN.record(accountID: accountID, failedVersion: failedVersion)
                        return (RcloneService(executableURL: serveAuthRetryWrapper), UInt64(call))
                    },
                    aria2Locator: { aria2URL },
                    resumableSingleFileThreshold: 1
                )

                let attrsN = try FileManager.default.attributesOfItem(
                    atPath: bucketDir.appendingPathComponent(fileNameN).path
                )
                let sizeN = (attrsN[.size] as? NSNumber)?.int64Value ?? 0
                let jobN = DownloadJob(
                    accountID: "local:serve-401",
                    remoteName: "LocalServe",
                    providerID: .oneDrive,
                    engineID: .rclone,
                    sourcePath: "bucket/\(fileNameN)",
                    name: fileNameN,
                    isDirectory: false,
                    destinationURL: destURLN,
                    expectedSize: sizeN,
                    allowOverwrite: false
                )

                try await engineN.download(job: jobN) { _ in }
                let callsN = recorderN.snapshot()
                check(callsN.map(\.failedVersion) == [nil, 1], "B-1.2n: serve http auth failure triggered 1-time refresh [nil, 1]")
                check(sha256Hex(of: destURLN) == expectedSHAN, "B-1.2n: file downloaded with exact SHA-256 after serve http auth retry")
            } catch {
                check(false, "B-1.2n: unexpected error \(error)")
            }
        } catch {
            check(false, "B-1.2j..n setup failed: \(error)")
        }

        // =====================================================================
        // B-1.2g: ProviderRcloneStorageAdapter 1-time auth retry
        // =====================================================================
        print("— B-1.2g. ProviderRcloneStorageAdapter: 401 на lsjson -> preflight refresh -> успех")
        do {
            let traceFile = tempRoot.appendingPathComponent("adapter-trace.log")
            let mockScript = try writeExecutableScript(
                """
                #!/bin/sh
                CMD="$1"
                echo "$CMD" >> "\(traceFile.path)"
                CONFIG_PATH=""
                PREV=""
                for arg in "$@"; do
                    if [ "$PREV" = "--config" ]; then
                        CONFIG_PATH="$arg"
                        break
                    fi
                    PREV="$arg"
                done
                if [ "$CMD" = "about" ]; then
                    if [ -n "$CONFIG_PATH" ] && [ -f "$CONFIG_PATH" ]; then
                        TMP_CFG="${CONFIG_PATH}.tmp"
                        sed 's|^token = .*|token = {"access_token":"access_v2","refresh_token":"rt-v2","expiry":"2099-01-01T00:00:00Z"}|' "$CONFIG_PATH" > "$TMP_CFG"
                        mv "$TMP_CFG" "$CONFIG_PATH"
                    fi
                    echo '{"total":1000,"used":100,"free":900}'
                    exit 0
                fi
                if [ "$CMD" = "lsjson" ]; then
                    if [ -n "$CONFIG_PATH" ] && grep -q "access_v2" "$CONFIG_PATH"; then
                        echo '[{"Path":"Report.pdf","Name":"Report.pdf","Size":4096,"MimeType":"application/pdf","ModTime":"2026-01-15T12:00:00Z","IsDir":false}]'
                        exit 0
                    fi
                    echo "couldn't fetch token: 401 unauthorized" >&2
                    exit 1
                fi
                echo "unexpected command: $CMD" >&2
                exit 1
                """,
                name: "mock-rclone-adapter.sh"
            )

            let store = InMemorySecretStore()
            let accountsFile = tempRoot.appendingPathComponent("accounts-adapter.json")
            let accountManager = AccountManager(
                credentialStore: store,
                metadataStore: AppAccountStore(fileURL: accountsFile),
                cleanupRuntimeConfigs: false
            )
            accountManager.updateExecutableURL(mockScript)

            let account = try accountManager.addCloudAccount(
                providerID: .oneDrive,
                displayName: "Work OneDrive",
                credentials: credentials(validV1)
            )
            let connection = accountManager.storageConnection(forAccount: account)
            let adapter = ProviderRcloneStorageAdapter(providerID: .oneDrive, accountManager: accountManager)

            let items = try await adapter.list(connection: connection, path: "")
            check(items.count == 1, "list() вернул 1 элемент после auth-retry")
            check(items.first?.name == "Report.pdf" && items.first?.size == 4096, "Разобран StorageItem Report.pdf (4096 байт)")

            let trace = ((try? String(contentsOf: traceFile, encoding: .utf8)) ?? "")
                .split(whereSeparator: \.isNewline)
                .map(String.init)
            check(trace == ["lsjson", "about", "lsjson"], "Последовательность rclone-команд: lsjson -> about (preflight) -> lsjson (получено: \(trace))")

            if let appID = account.appAccountID {
                check((try? store.readToken(for: appID))?.contains("rt-v2") == true, "Обновлённый refresh-токен rt-v2 сохранён в SecretStore")
            } else {
                check(false, "У облачного аккаунта отсутствует appAccountID")
            }
        } catch {
            check(false, "B-1.2g: неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-2: Periodic in-flight token checkpointing (crash safety)
        // =====================================================================
        print("— B-2.1. Периодический in-flight checkpointing (t1 -> t2 + malformed JSON + concurrent beginOperation)")
        do {
            let store = InMemorySecretStore()
            let preflightCalls = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.network), calls: preflightCalls)
            )
            let appID = UUID()

            let initialLease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(tokenT0))
            let leaseBox = TestLeaseBox(initialLease)
            let remoteConfig = RcloneRemoteConfig(
                providerID: .oneDrive,
                remoteName: "OD_Checkpoint",
                backendType: "onedrive",
                tokenJSON: tokenT0,
                options: [:]
            )

            let synchronizer: @Sendable (String) async -> Void = { updatedToken in
                let current = leaseBox.get()
                if let next = await coordinator.checkpointOperation(current, refreshedToken: updatedToken) {
                    leaseBox.set(next)
                }
            }

            try await SecureRcloneConfig.withRemoteConfig(
                remoteConfig,
                tokenSynchronizer: synchronizer,
                tokenSyncInterval: 0.05
            ) { configURL in
                // 1) Первая ротация во время работающей операции -> должна попасть в store ДО выхода!
                let cfg1 = "[OD_Checkpoint]\ntype = onedrive\ntoken = \(tokenT1)\n"
                try Data(cfg1.utf8).write(to: configURL)
                try? await Task.sleep(nanoseconds: 170_000_000)

                let storedAfterT1 = (try? store.readToken(for: appID)) ?? ""
                let leaseAfterT1 = leaseBox.get()
                check(storedAfterT1.contains("rt-1"), "In-flight t1 уже сохранён в store ДО завершения операции (crash safety)")
                check(leaseAfterT1.version == 2, "Версия lease выросла 1 -> 2 во время операции")

                // 2) Параллельная короткая операция получает t1 мгновенно без preflight.
                let concurrentLease = try await coordinator.beginOperation(
                    appAccountID: appID,
                    initial: credentials(tokenT0)
                )
                check(concurrentLease.credentials.tokenJSON == tokenT1, "Параллельная beginOperation сразу получила t1 (rt-1)")
                check(concurrentLease.version == 2, "Параллельная операция получила версию 2")
                check(preflightCalls.count == 0, "Preflight не запускался для параллельной операции")

                // 3) Некорректный/недописанный JSON игнорируется без повреждения store и версии.
                let brokenCfg = "[OD_Checkpoint]\ntype = onedrive\ntoken = {partial\n"
                try Data(brokenCfg.utf8).write(to: configURL)
                try? await Task.sleep(nanoseconds: 130_000_000)

                let storedAfterBroken = (try? store.readToken(for: appID)) ?? ""
                check(storedAfterBroken.contains("rt-1"), "Битый JSON не повредил сохранённый токен rt-1")
                check(leaseBox.get().version == 2, "Битый JSON не увеличил версию координатора")

                // 4) Вторая валидная ротация внутри той же работающей операции -> 2 -> 3.
                let cfg2 = "[OD_Checkpoint]\ntype = onedrive\ntoken = \(tokenT2)\n"
                try Data(cfg2.utf8).write(to: configURL)
                try? await Task.sleep(nanoseconds: 170_000_000)

                let storedAfterT2 = (try? store.readToken(for: appID)) ?? ""
                let leaseAfterT2 = leaseBox.get()
                check(storedAfterT2.contains("rt-2"), "In-flight t2 сохранён в store ДО завершения операции")
                check(leaseAfterT2.version == 3, "Версия lease выросла 2 -> 3 внутри той же операции")
            }

            check((try? store.readToken(for: appID))?.contains("rt-2") == true, "После завершения withRemoteConfig в store остаётся rt-2")
        } catch {
            check(false, "B-2.1: неожиданная ошибка \(error)")
        }

        print("— B-2.2. Reconnect во время длительной операции: старые checkpoint'ы отвергаются")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()

            let oldLease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(tokenT0))
            let leaseBox = TestLeaseBox(oldLease)
            let remoteConfig = RcloneRemoteConfig(
                providerID: .oneDrive,
                remoteName: "OD_Reconn",
                backendType: "onedrive",
                tokenJSON: tokenT0,
                options: [:]
            )

            let synchronizer: @Sendable (String) async -> Void = { updatedToken in
                let current = leaseBox.get()
                if let next = await coordinator.checkpointOperation(current, refreshedToken: updatedToken) {
                    leaseBox.set(next)
                }
            }

            try await SecureRcloneConfig.withRemoteConfig(
                remoteConfig,
                tokenSynchronizer: synchronizer,
                tokenSyncInterval: 0.05
            ) { configURL in
                try await coordinator.reconnect(appAccountID: appID, credentials: credentials(tokenReconnected))

                let staleCfg = "[OD_Reconn]\ntype = onedrive\ntoken = \(tokenOldGen)\n"
                try Data(staleCfg.utf8).write(to: configURL)
                try? await Task.sleep(nanoseconds: 150_000_000)

                let directCheckpoint = await coordinator.checkpointOperation(oldLease, refreshedToken: tokenOldGen)
                check(directCheckpoint == nil, "checkpointOperation со старым поколением вернул nil")

                let stored = (try? store.readToken(for: appID)) ?? ""
                check(stored.contains("rt-reconn") && !stored.contains("rt-old-gen"), "Reconnect-секреты не перезаписаны старым checkpoint'ом")
            }

            let finalStored = (try? store.readToken(for: appID)) ?? ""
            check(finalStored.contains("rt-reconn") && !finalStored.contains("rt-old-gen"), "Финальная синхронизация после выхода тоже не перезаписала reconnect")
        } catch {
            check(false, "B-2.2: неожиданная ошибка \(error)")
        }

        print("— B-2.3. Delete во время длительной операции: checkpoint не воскрешает секреты")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()

            let oldLease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(tokenT0))
            let leaseBox = TestLeaseBox(oldLease)
            let remoteConfig = RcloneRemoteConfig(
                providerID: .oneDrive,
                remoteName: "OD_Del",
                backendType: "onedrive",
                tokenJSON: tokenT0,
                options: [:]
            )

            let synchronizer: @Sendable (String) async -> Void = { updatedToken in
                let current = leaseBox.get()
                if let next = await coordinator.checkpointOperation(current, refreshedToken: updatedToken) {
                    leaseBox.set(next)
                }
            }

            try await SecureRcloneConfig.withRemoteConfig(
                remoteConfig,
                tokenSynchronizer: synchronizer,
                tokenSyncInterval: 0.05
            ) { configURL in
                try await coordinator.delete(appAccountID: appID)

                let ghostCfg = "[OD_Del]\ntype = onedrive\ntoken = \(tokenGhost)\n"
                try Data(ghostCfg.utf8).write(to: configURL)
                try? await Task.sleep(nanoseconds: 150_000_000)

                check((try? store.readToken(for: appID)) == nil, "Периодический checkpoint после delete не воскресил секреты")
            }

            check((try? store.readToken(for: appID)) == nil, "Финальный checkpoint после delete не воскресил секреты")
        } catch {
            check(false, "B-2.3: неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-3.1: Exponential backoff schedule, cap & state callbacks (ManualClock)
        // =====================================================================
        print("— B-3.1. Экспоненциальный backoff (10 -> 20 -> 40 -> 80 -> 160 -> 300 -> 300) и ManualClock")
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_000_000))
            let counter = InMemoryCounter()
            let backoffRecorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.network), delayNanos: 0, calls: counter),
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in
                    backoffRecorder.record(id: id, state: state)
                }
            )
            let appID = UUID()

            let expectedSchedule: [TimeInterval] = [10, 20, 40, 80, 160, 300, 300]
            for (index, expectedDelay) in expectedSchedule.enumerated() {
                let failureNum = index + 1
                do {
                    _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                    check(false, "Отказ \(failureNum): ожидалась ошибка .network")
                } catch let error as CloudCredentialUnavailableError {
                    check(error.failure == .network, "Отказ \(failureNum): failure == .network")
                    check(error.consecutiveFailures == failureNum, "Отказ \(failureNum): consecutiveFailures == \(failureNum)")
                }

                let activeState = await coordinator.backoffState(appAccountID: appID)
                check(activeState != nil, "Отказ \(failureNum): backoffState активен сразу после сбоя")
                check(
                    activeState?.consecutiveFailures == failureNum && activeState?.backoffDuration == expectedDelay,
                    "Отказ \(failureNum): backoffDuration == \(Int(expectedDelay))s (получено \(activeState?.backoffDuration ?? -1))"
                )

                if failureNum == 1 {
                    // Немедленный повтор должен вернуть .cooldownRetry без вызова refreshProvider.
                    do {
                        _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                        check(false, "Повтор в окне backoff должен бросить .cooldownRetry")
                    } catch let error as CloudCredentialUnavailableError {
                        check(error.failure == .cooldownRetry, "Немедленный повтор: failure == .cooldownRetry")
                        check(abs((error.retryAfter ?? 0) - 10) < 0.01, "Немедленный повтор: retryAfter ≈ 10s (получено \(error.retryAfter ?? -1))")
                        check(error.consecutiveFailures == 1, "Немедленный повтор: consecutiveFailures == 1")
                        check(error.underlyingFailure == .network, "Немедленный повтор: underlyingFailure == .network")
                        check(
                            error.errorDescription?.lowercased().contains("try again") == true,
                            "Немедленный повтор: errorDescription содержит 'try again'"
                        )
                    }
                    check(counter.count == 1, "В окне backoff refreshProvider не вызывался повторно")

                    // Внутри окна backoffState всё ещё не nil; по истечении — nil.
                    clock.advance(by: 5)
                    let midState = await coordinator.backoffState(appAccountID: appID)
                    check(midState != nil && midState?.remainingSeconds(at: clock.now()) == 5, "На середине окна backoffState активен (remaining=5s)")
                    clock.advance(by: 5)
                    let expiredState = await coordinator.backoffState(appAccountID: appID)
                    check(expiredState == nil, "По достижении nextRetryAt backoffState == nil")
                } else {
                    clock.advance(by: expectedDelay)
                    let afterWindow = await coordinator.backoffState(appAccountID: appID)
                    check(afterWindow == nil, "После продвижения часов на \(Int(expectedDelay))s backoffState == nil")
                }
            }

            let events = backoffRecorder.events(for: appID)
            check(events.count == expectedSchedule.count, "onBackoffStateChanged вызван \(expectedSchedule.count) раз на сбоях")
            check(
                events.compactMap { $0?.backoffDuration } == expectedSchedule,
                "onBackoffStateChanged передал точную последовательность задержек \(expectedSchedule.map(Int.init))"
            )
        } catch {
            check(false, "B-3.1: неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-3.2: Backoff reset paths
        // =====================================================================
        print("— B-3.2. Сброс backoff: .refreshed, .unchanged, checkpointOperation, reconnect, delete")

        // 5a: Reset on .refreshed
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_001_000))
            let outcomeBox = MutableOutcomeBox(.failed(.network))
            let recorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: { _, _ in outcomeBox.get() },
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in recorder.record(id: id, state: state) }
            )
            let appID = UUID()

            // Два сбоя -> backoff 10s, затем 20s.
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            clock.advance(by: 10)
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check((await coordinator.backoffState(appAccountID: appID))?.backoffDuration == 20, "Reset(.refreshed): разогнано до 20s")
            clock.advance(by: 20)

            // Успешный .refreshed -> сброс.
            outcomeBox.set(.refreshed(validV1))
            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(lease.credentials.tokenJSON == validV1, "Reset(.refreshed): получен обновлённый токен")
            check(await coordinator.backoffState(appAccountID: appID) == nil, "Reset(.refreshed): backoffState == nil")
            check(recorder.events(for: appID).last ?? nil == nil, "Reset(.refreshed): callback получил nil")

            // Следующий сбой должен снова начаться с 10s!
            outcomeBox.set(.failed(.network))
            _ = try? await coordinator.beginOperation(
                appAccountID: appID,
                initial: credentials(validV1),
                forceRefreshIfVersion: lease.version
            )
            let afterReset = await coordinator.backoffState(appAccountID: appID)
            check(
                afterReset?.consecutiveFailures == 1 && afterReset?.backoffDuration == 10,
                "Reset(.refreshed): следующий сбой начинается заново с 10s"
            )
        } catch {
            check(false, "B-3.2a (.refreshed): неожиданная ошибка \(error)")
        }

        // 5b: Reset on .unchanged
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_002_000))
            let outcomeBox = MutableOutcomeBox(.failed(.network))
            let recorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: { _, _ in outcomeBox.get() },
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in recorder.record(id: id, state: state) }
            )
            let appID = UUID()

            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            clock.advance(by: 10)
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check((await coordinator.backoffState(appAccountID: appID))?.backoffDuration == 20, "Reset(.unchanged): разогнано до 20s")
            clock.advance(by: 20)

            outcomeBox.set(.unchanged)
            _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(await coordinator.backoffState(appAccountID: appID) == nil, "Reset(.unchanged): backoffState == nil")
            check(recorder.events(for: appID).last ?? nil == nil, "Reset(.unchanged): callback получил nil")

            outcomeBox.set(.failed(.network))
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            let afterReset = await coordinator.backoffState(appAccountID: appID)
            check(
                afterReset?.consecutiveFailures == 1 && afterReset?.backoffDuration == 10,
                "Reset(.unchanged): следующий сбой начинается заново с 10s"
            )
        } catch {
            check(false, "B-3.2b (.unchanged): неожиданная ошибка \(error)")
        }

        // 5c: Reset on checkpointOperation
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_003_000))
            let recorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.network), delayNanos: 0),
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in recorder.record(id: id, state: state) }
            )
            let appID = UUID()

            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1))
            // Вызываем 2 сбоя через forceRefreshIfVersion -> 10s, затем 20s.
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1), forceRefreshIfVersion: 1)
            clock.advance(by: 10)
            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV1), forceRefreshIfVersion: 1)
            check((await coordinator.backoffState(appAccountID: appID))?.backoffDuration == 20, "Reset(checkpoint): разогнано до 20s")

            let updatedLease = await coordinator.checkpointOperation(lease, refreshedToken: validV2)
            check(updatedLease?.version == 2, "Reset(checkpoint): checkpointOperation применился (v2)")
            check(await coordinator.backoffState(appAccountID: appID) == nil, "Reset(checkpoint): backoffState == nil")
            check(recorder.events(for: appID).last ?? nil == nil, "Reset(checkpoint): callback получил nil")

            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(validV2), forceRefreshIfVersion: 2)
            let afterReset = await coordinator.backoffState(appAccountID: appID)
            check(
                afterReset?.consecutiveFailures == 1 && afterReset?.backoffDuration == 10,
                "Reset(checkpoint): следующий сбой начинается заново с 10s"
            )
        } catch {
            check(false, "B-3.2c (checkpoint): неожиданная ошибка \(error)")
        }

        // 5d: Reset on reconnect (даже в разгар backoff — сразу разрешает операции)
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_004_000))
            let recorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.network), delayNanos: 0),
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in recorder.record(id: id, state: state) }
            )
            let appID = UUID()

            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(await coordinator.backoffState(appAccountID: appID) != nil, "Reset(reconnect): аккаунт в активном backoff")

            // Без продвижения часов выполняем reconnect.
            try await coordinator.reconnect(appAccountID: appID, credentials: credentials(tokenReconnected))
            check(await coordinator.backoffState(appAccountID: appID) == nil, "Reset(reconnect): backoffState == nil сразу после reconnect")
            check(recorder.events(for: appID).last ?? nil == nil, "Reset(reconnect): callback получил nil")

            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(lease.credentials.tokenJSON == tokenReconnected, "Reset(reconnect): операция сразу выполняется без ожидания окна")
        } catch {
            check(false, "B-3.2d (reconnect): неожиданная ошибка \(error)")
        }

        // 5e: Reset on delete
        do {
            let store = InMemorySecretStore()
            let clock = ManualClock(Date(timeIntervalSince1970: 1_700_005_000))
            let recorder = BackoffRecorder()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: makeProvider(outcome: .failed(.network), delayNanos: 0),
                backoffBaseDelay: 10,
                backoffMaxDelay: 300,
                now: { clock.now() },
                onBackoffStateChanged: { id, state in recorder.record(id: id, state: state) }
            )
            let appID = UUID()

            _ = try? await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(await coordinator.backoffState(appAccountID: appID) != nil, "Reset(delete): аккаунт в активном backoff")

            try await coordinator.delete(appAccountID: appID)
            check(await coordinator.backoffState(appAccountID: appID) == nil, "Reset(delete): backoffState == nil после delete")
            check(recorder.events(for: appID).last ?? nil == nil, "Reset(delete): callback получил nil")
        } catch {
            check(false, "B-3.2e (delete): неожиданная ошибка \(error)")
        }

        // =====================================================================
        // B-3.3: StorageBrowserViewModel.loadInitial() preserves original error
        // =====================================================================
        print("— B-3.3. StorageBrowserViewModel.loadInitial() не перезаписывает исходную CloudCredentialUnavailableError")
        do {
            let mockAdapter = MockCredentialErrorBrowserAdapter()
            let registry = ProviderRegistry(registerBuiltIns: true)
            registry.registerBrowserAdapter(for: .oneDrive) { mockAdapter }

            let viewModel = StorageBrowserViewModel(registry: registry)
            let connection = StorageConnection(
                id: UUID(),
                providerID: .oneDrive,
                displayName: "Test OneDrive",
                remoteName: "OD_VM",
                type: .appAccount,
                configurationIdentifier: "app:vm-test",
                createdAt: Date()
            )
            viewModel.selectConnection(connection)

            await viewModel.loadInitial()
            check(mockAdapter.callCount == 1, "loadInitial() вызвал адаптер ровно 1 раз (без автоповтора в cooldown)")
            check(
                viewModel.errorMessage?.contains("Reconnect your account") == true,
                "errorMessage сохраняет исходную ошибку .invalidGrant ('Reconnect your account'), получено: \(viewModel.errorMessage ?? "nil")"
            )
            check(
                viewModel.errorMessage?.lowercased().contains("try again") != true,
                "errorMessage не перезаписана .cooldownRetry"
            )
            check(!viewModel.loadedOnce, "loadedOnce остаётся false после отказа")
        }

        // =====================================================================
        print("----------------------------------------------------------------")
        let failures = failureCounter.count
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7A.4 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}

// MARK: - Test Doubles

private final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: String] = [:]

    func saveToken(_ token: String, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        tokens[accountID] = token
    }

    func readToken(for accountID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[accountID]
    }

    func deleteToken(for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        tokens.removeValue(forKey: accountID)
    }
}

private final class InMemoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.lock()
        defer { lock.unlock() }
        value += 1
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

private final class BackoffRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: [CloudPreflightBackoffState?]] = [:]

    func record(id: UUID, state: CloudPreflightBackoffState?) {
        lock.lock()
        defer { lock.unlock() }
        records[id, default: []].append(state)
    }

    func events(for id: UUID) -> [CloudPreflightBackoffState?] {
        lock.lock()
        defer { lock.unlock() }
        return records[id] ?? []
    }
}

private final class MutableOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: PreflightOutcome

    init(_ initial: PreflightOutcome) {
        self.outcome = initial
    }

    func get() -> PreflightOutcome {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }

    func set(_ next: PreflightOutcome) {
        lock.lock()
        defer { lock.unlock() }
        outcome = next
    }
}

private final class TestLeaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: CloudCredentialCoordinator.Lease

    init(_ lease: CloudCredentialCoordinator.Lease) {
        self.lease = lease
    }

    func get() -> CloudCredentialCoordinator.Lease {
        lock.lock()
        defer { lock.unlock() }
        return lease
    }

    func set(_ newLease: CloudCredentialCoordinator.Lease) {
        lock.lock()
        defer { lock.unlock() }
        lease = newLease
    }
}

private final class ProviderCallRecorder: @unchecked Sendable {
    struct Call: Equatable {
        let accountID: String
        let failedVersion: UInt64?
    }

    private let lock = NSLock()
    private var calls: [Call] = []

    func record(accountID: String, failedVersion: UInt64?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        calls.append(Call(accountID: accountID, failedVersion: failedVersion))
        return calls.count
    }

    func snapshot() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

@MainActor
private final class MockRcloneSerializationEngine: DownloadEngine {
    let kind: DownloadEngineKind = .rclone

    private let jobDurationNanos: UInt64
    private var activePerAccount: [String: Int] = [:]
    private var maxPerAccount: [String: Int] = [:]
    private var totalActive = 0
    private(set) var maxTotalActive = 0

    init(jobDurationNanos: UInt64) {
        self.jobDurationNanos = jobDurationNanos
    }

    func maxActive(for accountID: String) -> Int {
        maxPerAccount[accountID] ?? 0
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let currentForAccount = (activePerAccount[job.accountID] ?? 0) + 1
        activePerAccount[job.accountID] = currentForAccount
        maxPerAccount[job.accountID] = max(maxPerAccount[job.accountID] ?? 0, currentForAccount)

        totalActive += 1
        maxTotalActive = max(maxTotalActive, totalActive)

        defer {
            activePerAccount[job.accountID] = max(0, (activePerAccount[job.accountID] ?? 1) - 1)
            totalActive = max(0, totalActive - 1)
        }

        progress(DownloadEngineProgress(bytes: 50, totalBytes: 100))
        try await Task.sleep(nanoseconds: jobDurationNanos)
        progress(DownloadEngineProgress(bytes: 100, totalBytes: 100))
    }
}

@MainActor
private final class MockCredentialErrorBrowserAdapter: StorageBrowserAdapter {
    let providerID: ProviderID = .oneDrive
    private(set) var callCount = 0

    func list(connection: StorageConnection, path: String) async throws -> [StorageItem] {
        callCount += 1
        if callCount == 1 {
            throw CloudCredentialUnavailableError(failure: .invalidGrant)
        }
        throw CloudCredentialUnavailableError(failure: .cooldownRetry, retryAfter: 10)
    }
}
