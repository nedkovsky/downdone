import CryptoKit
import Foundation
import Network

/// Sub-stage 6.4 fixtures: concurrency gates, writer quiesce, atomic save rollback,
/// external SSD UUID swap rejection, separate restart staging, and browser targetJobID binding.
enum VerifyStage6RecoveryFixtures {
    @MainActor
    static func run(check: (Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-stage6-recovery-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            check(false, "stage 6.4 fixture temp dir created: \(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let service = RcloneService(executableURL: URL(fileURLWithPath: "/usr/bin/true"))

        // MARK: - 1. Concurrent replacement race & active writer quiesce

        do {
            let historyURL = root.appendingPathComponent("race-history.json")
            let destURL = root.appendingPathComponent("quiesce.bin")
            let partURL = root.appendingPathComponent(".quiesce.bin.downdone-part")
            let sidecarURL = root.appendingPathComponent(".quiesce.bin.downdone-part.json")
            let prefixData = Data((0..<256).map { UInt8($0 % 251) })
            try prefixData.write(to: partURL)
            let sidecarObj: [String: String] = ["identity": "old-id", "etag": "\"v1\""]
            try JSONSerialization.data(withJSONObject: sidecarObj).write(to: sidecarURL)

            let stubEngine = QuiesceTestPausableEngine(partialURL: partURL)
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                publicEngine: PublicDownloadEngine(),
                aria2Engine: stubEngine,
                serviceProvider: { _ in service }
            )

            let jobID = manager.enqueue([DownloadRequest(
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: "https://old.example.test/quiesce.bin",
                name: "quiesce.bin",
                isDirectory: false,
                expectedSize: 1024,
                destinationURL: destURL,
                allowOverwrite: false
            )])[0]

            await stubEngine.waitUntilStarted()

            let gateEntered = AsyncGate()
            let gateRelease = AsyncGate()
            let candidate = URL(string: "https://mirror.example.test/quiesce.bin")!
            let verifier = DownloadLinkReplacementVerifier(
                resolveLink: { url in
                    ResolvedLink(
                        providerID: .http,
                        originalURL: url,
                        normalizedURL: url,
                        resourceType: .file,
                        name: "quiesce.bin",
                        size: 1024,
                        metadata: [:],
                        availableActions: [.download],
                        payload: ["directURL": url.absoluteString]
                    )
                },
                fetchRange: { url, start, end, _, _, computeSHA, _ in
                    if start == 0 && end == 0 {
                        await gateEntered.open()
                        await gateRelease.wait()
                    }
                    let slice = Data((Int(start)...Int(end)).map { UInt8($0 % 251) })
                    let sha = computeSHA ? SHA256.hash(data: slice).map { String(format: "%02x", $0) }.joined() : nil
                    return HTTPRangeProbeResponse(
                        statusCode: 206,
                        finalURL: url,
                        contentType: "application/octet-stream",
                        contentDispositionAttachment: false,
                        contentEncoding: nil,
                        contentRangeStart: start,
                        contentRangeEnd: end,
                        contentRangeTotal: 1024,
                        contentLength: Int64(slice.count),
                        rawETag: "\"v1\"",
                        lastModified: nil,
                        wireBytesReceived: Int64(slice.count),
                        sha256Digest: sha,
                        htmlSniffed: false,
                        bodyTooShortOrLong: false
                    )
                }
            )

            let verifyTask1 = Task { @MainActor in
                try await manager.verifyReplacementLink(
                    jobID: jobID,
                    candidateURLString: candidate.absoluteString,
                    allowFullPrefixRead: true,
                    verifier: verifier
                )
            }

            await gateEntered.wait()
            check(await stubEngine.didStopWriting, "6.4 quiesce: active writer stopped before verifier probe ran")

            var secondRejectedAsConcurrent = false
            do {
                _ = try await manager.verifyReplacementLink(
                    jobID: jobID,
                    candidateURLString: candidate.absoluteString,
                    allowFullPrefixRead: true,
                    verifier: verifier
                )
            } catch DownloadManager.LinkReplacementOperationError.concurrentReplacementInProgress {
                secondRejectedAsConcurrent = true
            }
            check(secondRejectedAsConcurrent, "6.4 race: concurrent replace on same job is rejected")

            await gateRelease.open()
            let session = try await verifyTask1.value
            let isVerified: Bool = if case .verifiedDirectResume(_, _, let offset, let wire, _) = session.outcome {
                offset == 256 && wire > 0
            } else { false }
            check(isVerified, "6.4 quiesce+verify: verified session returns exact prefix offset")
        } catch {
            check(false, "6.4 race/quiesce unexpected error: \(error)")
        }

        // MARK: - 2. Persistence-failure atomic rollback

        do {
            let historyURL = root.appendingPathComponent("rollback-history.json")
            let destURL = root.appendingPathComponent("rollback.bin")
            let partURL = root.appendingPathComponent(".rollback.bin.downdone-part")
            let sidecarURL = root.appendingPathComponent(".rollback.bin.downdone-part.json")
            let prefixData = Data((0..<256).map { UInt8(($0 + 3) % 251) })
            try prefixData.write(to: partURL)
            try JSONSerialization.data(withJSONObject: ["identity": "orig", "etag": "\"v1\""]).write(to: sidecarURL)

            var failSaves = false
            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: "https://old.example.test/rollback.bin",
                name: "rollback.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: 1024,
                allowOverwrite: false
            )
            seeded.status = .paused
            seeded.bytesDownloaded = 256
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                historySaveHook: { snapshot in
                    if failSaves {
                        throw DownloadHistoryStoreError.cannotWrite
                    }
                    try DownloadHistoryStore(fileURL: historyURL).save(snapshot)
                },
                serviceProvider: { _ in service }
            )
            let verifier = makeIdentityMatchVerifier(total: 1024, prefixData: prefixData, etag: "\"v1\"")
            let session = try await manager.verifyReplacementLink(
                jobID: jobID,
                candidateURLString: "https://new.example.test/rollback.bin",
                allowFullPrefixRead: true,
                verifier: verifier
            )

            failSaves = true
            var rolledBack = false
            do {
                _ = try await manager.commitVerifiedReplacement(session: session, autoResume: false)
            } catch DownloadManager.LinkReplacementOperationError.persistenceFailed {
                rolledBack = true
            }
            failSaves = false

            let preservedJob = manager.jobs.first { $0.id == jobID }
            check(rolledBack, "6.4 rollback: commit throws persistenceFailed when save fails")
            check(
                preservedJob?.sourcePath == "https://old.example.test/rollback.bin",
                "6.4 rollback: original sourcePath restored in memory after save failure"
            )
            check(
                preservedJob?.status == .paused,
                "6.4 rollback: original paused status preserved after save failure"
            )
        } catch {
            check(false, "6.4 rollback unexpected error: \(error)")
        }

        // MARK: - 3. External SSD volume UUID mismatch / swap rejection

        do {
            let historyURL = root.appendingPathComponent("ssd-history.json")
            let mountDir = root.appendingPathComponent("MountedSSD", isDirectory: true)
            let subDir = mountDir.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let destURL = subDir.appendingPathComponent("movie.bin")
            let partURL = subDir.appendingPathComponent(".movie.bin.downdone-part")
            let sidecarURL = subDir.appendingPathComponent(".movie.bin.downdone-part.json")
            let prefixData = Data((0..<256).map { UInt8(($0 + 9) % 251) })
            try prefixData.write(to: partURL)
            try JSONSerialization.data(withJSONObject: ["identity": "ssd-id", "etag": "\"ssd1\""]).write(to: sidecarURL)

            var currentUUID = "VOL-ORIG-1111"
            let binding = ExternalDownloadDestination(
                uuid: "VOL-ORIG-1111",
                volumeName: "BackupSSD",
                components: ["Downloads", "movie.bin"]
            )
            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: "https://old.example.test/movie.bin",
                name: "movie.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: 1024,
                allowOverwrite: false,
                externalDestination: binding
            )
            seeded.status = .paused
            seeded.bytesDownloaded = 256
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                mountedDisks: {
                    [LocalDisk(
                        url: mountDir,
                        name: "BackupSSD",
                        uuid: currentUUID,
                        isExternal: true,
                        freeBytes: 10_000_000_000
                    )]
                },
                serviceProvider: { _ in service }
            )

            let verifier = makeIdentityMatchVerifier(total: 1024, prefixData: prefixData, etag: "\"ssd1\"")
            let session = try await manager.verifyReplacementLink(
                jobID: jobID,
                candidateURLString: "https://mirror.example.test/movie.bin",
                allowFullPrefixRead: true,
                verifier: verifier
            )

            // Swap SSD with DIFFERENT UUID at the EXACT SAME mount path & volume name!
            currentUUID = "VOL-SWAPPED-9999"
            var volumeRejected = false
            do {
                _ = try await manager.commitVerifiedReplacement(session: session, autoResume: false)
            } catch DownloadManager.LinkReplacementOperationError.externalVolumeMismatch {
                volumeRejected = true
            }
            check(volumeRejected, "6.4 SSD: swapped volume UUID at same mount path is rejected before commit")
        } catch {
            check(false, "6.4 SSD unexpected error: \(error)")
        }

        // MARK: - 4. Explicit restart separate staging & browser cancel/ambiguity

        do {
            let historyURL = root.appendingPathComponent("restart-history.json")
            let destURL = root.appendingPathComponent("restart.bin")
            let oldPartURL = root.appendingPathComponent(".restart.bin.downdone-part")
            let oldSidecarURL = root.appendingPathComponent(".restart.bin.downdone-part.json")
            let oldBytes = Data("OLD-PARTIAL-BYTES".utf8)
            try oldBytes.write(to: oldPartURL)
            try Data("{\"identity\":\"old\"}".utf8).write(to: oldSidecarURL)
            try Data("EXISTING-FINAL".utf8).write(to: destURL)

            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: "https://old.example.test/restart.bin",
                name: "restart.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: 1024,
                allowOverwrite: false
            )
            seeded.status = .paused
            seeded.bytesDownloaded = Int64(oldBytes.count)
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                serviceProvider: { _ in service }
            )

            // Browser session cancel leaves job untouched
            let sessionID = UUID()
            _ = try await manager.registerBrowserReplacementSession(sessionID: sessionID, targetJobID: jobID)
            manager.cancelBrowserReplacementSession(sessionID: sessionID)
            check(
                manager.jobs.first(where: { $0.id == jobID })?.sourcePath == "https://old.example.test/restart.bin",
                "6.4 browser: cancel leaves target job sourcePath untouched"
            )

            // Browser ambiguous filename detection
            let ambigSessionID = UUID()
            _ = try await manager.registerBrowserReplacementSession(sessionID: ambigSessionID, targetJobID: jobID)
            let ambigVerifier = makeIdentityMatchVerifier(total: 1024, prefixData: oldBytes, etag: "\"v2\"")
            let ambigDecision = try await manager.evaluateBrowserReplacementDownload(
                sessionID: ambigSessionID,
                suggestedFilename: "completely-other-file.zip",
                candidateURLString: "https://cdn.example.test/download?token=secret999",
                sourcePageURL: "https://cloud.example.test/share?id=folder1&token=secret999",
                allowFullPrefixRead: false,
                verifier: ambigVerifier
            )
            check(ambigDecision.isAmbiguousFilename, "6.4 browser: different filename flags ambiguity without auto-commit")
            check(
                manager.jobs.first(where: { $0.id == jobID })?.sourcePath == "https://old.example.test/restart.bin",
                "6.4 browser: ambiguous candidate never auto-mutates job"
            )

            // Unconfirmed restart refuses
            var unconfirmedRejected = false
            do {
                _ = try await manager.restartJobWithNewLink(
                    jobID: jobID,
                    candidateURLString: "https://new.example.test/restart.bin",
                    confirmedByUser: false,
                    autoStart: false
                )
            } catch DownloadManager.LinkReplacementOperationError.restartRequiresConfirmation {
                unconfirmedRejected = true
            }
            check(unconfirmedRejected, "6.4 restart: refuses without explicit user confirmation")

            // Confirmed restart uses separate staging file and keeps old partial intact
            let report = try await manager.restartJobWithNewLink(
                jobID: jobID,
                candidateURLString: "https://new.example.test/restart.bin?token=transientSecret",
                confirmedByUser: true,
                sourcePageURL: "https://cloud.example.test/page?id=123&token=transientSecret",
                isCapabilitySecretURL: true,
                autoStart: false
            )
            check(report.usedSeparateRestartStaging, "6.4 restart: marks usedSeparateRestartStaging")
            check(
                report.stagingFilePath?.contains(".downdone.restart-") == true,
                "6.4 restart: allocates separate .downdone.restart-<opID>.part staging path"
            )
            check(
                FileManager.default.fileExists(atPath: oldPartURL.path),
                "6.4 restart: preserves pre-existing partial before completion"
            )
            check(
                (try? Data(contentsOf: historyURL)).map { String(decoding: $0, as: UTF8.self).contains("transientSecret") } == false,
                "6.4 restart: capability secret never leaks into saved history JSON"
            )
        } catch {
            check(false, "6.4 restart/browser unexpected error: \(error)")
        }

        // MARK: - 5. End-to-end loopback HTTP atomic replacement resume + separate wire bytes

        do {
            let fullPayload = Data((0..<4096).map { UInt8(($0 * 7 + 13) % 251) })
            let resumeOffset = 1024
            let partialSlice = Data(fullPayload[0..<resumeOffset])
            let etag = "\"mirror-v1\""

            let server = try LoopbackMirrorHTTPServer(payload: fullPayload, etag: etag)
            try await server.start()
            defer { server.stop() }

            let historyURL = root.appendingPathComponent("e2e-history.json")
            let destURL = root.appendingPathComponent("mirror.bin")
            let partURL = root.appendingPathComponent(".mirror.bin.downdone-part")
            let sidecarURL = root.appendingPathComponent(".mirror.bin.downdone-part.json")
            try partialSlice.write(to: partURL)
            try JSONSerialization.data(withJSONObject: ["identity": "old-mirror", "etag": etag]).write(to: sidecarURL)

            let publicEngine = PublicDownloadEngine(isAllowedDownloadURL: { url in
                url.host == "127.0.0.1"
            })
            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: "https://expired.example.test/mirror.bin",
                name: "mirror.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: Int64(fullPayload.count),
                allowOverwrite: false
            )
            seeded.status = .paused
            seeded.bytesDownloaded = Int64(resumeOffset)
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                publicEngine: publicEngine,
                serviceProvider: { _ in service }
            )

            let mirrorURL = URL(string: "http://127.0.0.1:\(server.boundPort)/mirror.bin")!
            let verifier = DownloadLinkReplacementVerifier(
                allowLoopbackForTesting: true,
                resolveLink: { url in
                    ResolvedLink(
                        providerID: .http,
                        originalURL: url,
                        normalizedURL: url,
                        resourceType: .file,
                        name: "mirror.bin",
                        size: Int64(fullPayload.count),
                        metadata: [:],
                        availableActions: [.download],
                        payload: ["directURL": url.absoluteString]
                    )
                }
            )

            let session = try await manager.verifyReplacementLink(
                jobID: jobID,
                candidateURLString: mirrorURL.absoluteString,
                allowFullPrefixRead: true,
                verifier: verifier
            )
            let commit = try await manager.commitVerifiedReplacement(session: session, autoResume: true)
            check(commit.jobID == jobID, "6.4 e2e: commit keeps exact same job UUID")
            check(commit.resumeOffset == Int64(resumeOffset), "6.4 e2e: commit resume offset is 1024")

            // Wait for DownloadManager queue completion
            for _ in 0..<200 {
                if let job = manager.jobs.first(where: { $0.id == jobID }), job.status.isTerminal {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let finalJob = manager.jobs.first(where: { $0.id == jobID })
            check(finalJob?.status == .completed, "6.4 e2e: job completes via same UUID")
            let delivered = try? Data(contentsOf: destURL)
            check(delivered == fullPayload, "6.4 e2e: delivered bytes match original 4096-byte payload")
            let verWire = Int64(finalJob?.metadata["verificationWireBytes"] ?? "-1") ?? -1
            let resWire = Int64(finalJob?.metadata["resumedWireBytes"] ?? "-1") ?? -1
            check(verWire == Int64(1 + resumeOffset), "6.4 e2e: verificationWireBytes logged separately (\(verWire))")
            check(resWire == Int64(fullPayload.count - resumeOffset), "6.4 e2e: resumedWireBytes equals remaining tail (\(resWire))")
        } catch {
            check(false, "6.4 e2e unexpected error: \(error)")
        }
    }

    private static func makeIdentityMatchVerifier(
        total: Int64,
        prefixData: Data,
        etag: String
    ) -> DownloadLinkReplacementVerifier {
        let sha = SHA256.hash(data: prefixData).map { String(format: "%02x", $0) }.joined()
        return DownloadLinkReplacementVerifier(
            resolveLink: { url in
                ResolvedLink(
                    providerID: .http,
                    originalURL: url,
                    normalizedURL: url,
                    resourceType: .file,
                    name: url.lastPathComponent,
                    size: total,
                    metadata: [:],
                    availableActions: [.download],
                    payload: ["directURL": url.absoluteString]
                )
            },
            fetchRange: { url, start, end, _, _, computeSHA, _ in
                let wireLen = max(1, end - start + 1)
                return HTTPRangeProbeResponse(
                    statusCode: 206,
                    finalURL: url,
                    contentType: "application/octet-stream",
                    contentDispositionAttachment: false,
                    contentEncoding: nil,
                    contentRangeStart: start,
                    contentRangeEnd: end,
                    contentRangeTotal: total,
                    contentLength: wireLen,
                    rawETag: etag,
                    lastModified: nil,
                    wireBytesReceived: wireLen,
                    sha256Digest: computeSHA ? sha : nil,
                    htmlSniffed: false,
                    bodyTooShortOrLong: false
                )
            }
        )
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { cont in
            if opened {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }
}

@MainActor
private final class QuiesceTestPausableEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .aria2
    private let partialURL: URL
    private(set) var didStopWriting = false
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var pausedIDs: Set<UUID> = []

    init(partialURL: URL) {
        self.partialURL = partialURL
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { cont in
            startWaiters.append(cont)
        }
    }

    func pause(jobID: UUID) async {
        pausedIDs.insert(jobID)
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        started = true
        let w = startWaiters
        startWaiters.removeAll()
        w.forEach { $0.resume() }

        while !pausedIDs.contains(job.id) {
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(10))
        }
        didStopWriting = true
        throw DownloadEngineError.pausedByUser
    }
}

private extension DownloadManager {
    @MainActor
    func enqueuePausedFixtureJob(
        sourcePath: String,
        destinationURL: URL,
        expectedSize: Int64,
        externalDestination: ExternalDownloadDestination? = nil
    ) -> UUID {
        let id = enqueue([DownloadRequest(
            accountID: "http",
            remoteName: "",
            publicKey: nil,
            providerID: .http,
            engineID: .publicHTTP,
            resourceType: .file,
            sourcePath: sourcePath,
            name: destinationURL.lastPathComponent,
            isDirectory: false,
            expectedSize: expectedSize,
            destinationURL: destinationURL,
            allowOverwrite: false,
            externalDestination: externalDestination
        )])[0]
        return id
    }
}

private final class LoopbackMirrorHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let payload: Data
    private let etag: String
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "dd.stage6.loopback")

    init(payload: Data, etag: String) throws {
        self.payload = payload
        self.etag = etag
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: .any)
        self.listener = l
        self.port = 0
    }

    private(set) var boundPort: UInt16 = 0

    func start() async throws {
        guard let listener else { return }
        listener.newConnectionHandler = { [payload, etag, queue] conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let rangeLine = req
                    .split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("range:") }
                let (statusLine, statusCode, rangeHeader, body): (String, Int, String?, Data) = {
                    if let rangeLine,
                       let eq = rangeLine.firstIndex(of: "="),
                       case let spec = String(rangeLine[rangeLine.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines),
                       case let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false),
                       parts.count == 2,
                       let start = Int(parts[0]),
                       start < payload.count {
                        let end = parts[1].isEmpty ? (payload.count - 1) : min(payload.count - 1, Int(parts[1]) ?? (payload.count - 1))
                        let slice = Data(payload[start...end])
                        return ("HTTP/1.1 206 Partial Content", 206, "bytes \(start)-\(end)/\(payload.count)", slice)
                    }
                    return ("HTTP/1.1 200 OK", 200, nil, payload)
                }()
                var headers = "\(statusLine)\r\nContent-Length: \(body.count)\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nConnection: close\r\n"
                if let rangeHeader {
                    headers += "Content-Range: \(rangeHeader)\r\n"
                }
                headers += "\r\n"
                _ = statusCode
                var full = Data(headers.utf8)
                full.append(body)
                conn.send(content: full, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue {
                        self?.boundPort = p
                    }
                    cont.resume()
                case .failed(let err):
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
