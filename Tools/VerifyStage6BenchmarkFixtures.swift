import CryptoKit
import Foundation
import Network

/// Sub-stage 6.6 benchmark fixtures: exact-byte verification of the main link recovery path.
/// File A: a paused 2 MiB job resumes its 512 KiB prefix through a mirror link and must finish
/// with the exact source SHA-256 and exact wire-byte telemetry.
/// File B: a mirror whose payload differs by a single byte at offset 131072 must be rejected
/// without touching the local partial data or the persisted source link.
enum VerifyStage6BenchmarkFixtures {
    @MainActor
    static func run(check: (Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-stage6-benchmark-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            check(false, "stage 6.6 benchmark temp dir created: \(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let service = RcloneService(executableURL: URL(fileURLWithPath: "/usr/bin/true"))
        let totalBytes = 2 * 1024 * 1024
        let resumeOffset = 524_288
        let sourcePageURL = "https://share.example.test/page?id=bench&token=benchSecret"

        let fileA = benchmarkPayload(bytes: totalBytes, seed: 0x51_51_51)
        var fileB = fileA
        fileB[131_072] ^= 0x01

        // File B shares its first and last 64 KiB with File A and only a strict
        // full-prefix comparison can tell the two payloads apart.
        check(fileB.count == fileA.count, "6.6 File B: same total size as File A (2 MiB)")
        check(
            Data(fileB[0..<65_536]) == Data(fileA[0..<65_536]),
            "6.6 File B: first 64 KiB identical to File A"
        )
        check(
            Data(fileB[(totalBytes - 65_536)..<totalBytes]) == Data(fileA[(totalBytes - 65_536)..<totalBytes]),
            "6.6 File B: last 64 KiB identical to File A"
        )
        check(fileB[131_072] != fileA[131_072], "6.6 File B: single byte flipped at offset 131072")

        let server: LoopbackBenchmarkHTTPServer
        do {
            server = try LoopbackBenchmarkHTTPServer(routes: [
                "/file-a.bin": BenchmarkHTTPRoute(payload: fileA, etag: "\"mirror-a\"", statusCode: 200),
                "/file-b.bin": BenchmarkHTTPRoute(payload: fileB, etag: "\"mirror-b\"", statusCode: 200),
                "/expired.bin": BenchmarkHTTPRoute(payload: Data("expired".utf8), etag: nil, statusCode: 403)
            ])
            try await server.start()
        } catch {
            check(false, "6.6 benchmark loopback server started: \(error)")
            return
        }
        defer { server.stop() }

        // Capture the ephemeral port once, before any request runs.
        let port = server.boundPort
        check(port != 0, "6.6 benchmark loopback server bound to an ephemeral loopback port")

        // MARK: - File A: expired link classification

        let expiredDisposition = CloudLinkErrorClassifier.classify(
            error: URLError(.badServerResponse),
            url: URL(string: "https://expired.example.test/file-a.bin"),
            httpStatus: 403,
            isTemporaryDirectURL: true
        )
        var expiredClassified = false
        if case .temporaryURLRefreshNeeded = expiredDisposition {
            expiredClassified = true
        }
        check(expiredClassified, "6.6 File A: HTTP 403 expired link classifies as temporary URL refresh")

        // MARK: - File A: resume 512 KiB prefix through the mirror and match exact SHA-256

        do {
            let historyURL = root.appendingPathComponent("benchmark-a-history.json")
            let destURL = root.appendingPathComponent("file-a.bin")
            let partURL = root.appendingPathComponent(".file-a.bin.downdone-part")
            let sidecarURL = partURL.appendingPathExtension("json")

            let prefix = Data(fileA[0..<resumeOffset])
            try prefix.write(to: partURL)
            try JSONSerialization.data(withJSONObject: [
                "identity": "seeded-file-a",
                "etag": "\"old-a\""
            ]).write(to: sidecarURL)

            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: "https://expired.example.test/file-a.bin",
                name: "file-a.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: Int64(totalBytes),
                allowOverwrite: false
            )
            seeded.status = .paused
            seeded.bytesDownloaded = Int64(resumeOffset)
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let publicEngine = PublicDownloadEngine(isAllowedDownloadURL: { url in
                url.host == "127.0.0.1"
            })
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                publicEngine: publicEngine,
                serviceProvider: { _ in service }
            )

            let mirrorURL = URL(string: "http://127.0.0.1:\(port)/file-a.bin?token=mirrorSecret")!
            let verifier = DownloadLinkReplacementVerifier(
                allowLoopbackForTesting: true,
                resolveLink: { url in
                    ResolvedLink(
                        providerID: .http,
                        originalURL: url,
                        normalizedURL: url,
                        resourceType: .file,
                        name: "file-a.bin",
                        size: Int64(totalBytes),
                        metadata: [:],
                        availableActions: [.download],
                        payload: ["directURL": url.absoluteString]
                    )
                }
            )
            let preResolved = ResolvedLink(
                providerID: .http,
                originalURL: mirrorURL,
                normalizedURL: mirrorURL,
                resourceType: .file,
                name: "file-a.bin",
                size: Int64(totalBytes),
                metadata: [:],
                availableActions: [.download],
                payload: ["directURL": mirrorURL.absoluteString]
            )

            let session = try await manager.verifyReplacementLink(
                jobID: jobID,
                candidateURLString: mirrorURL.absoluteString,
                preResolvedLink: preResolved,
                sourcePageURL: sourcePageURL,
                isCapabilitySecretURL: false,
                allowFullPrefixRead: true,
                verifier: verifier
            )
            let commit = try await manager.commitVerifiedReplacement(session: session, autoResume: true)
            check(commit.jobID == jobID, "6.6 File A: commit keeps the exact job UUID")
            check(commit.resumeOffset == Int64(resumeOffset), "6.6 File A: commit resumes at 524288 bytes")
            check(manager.jobs.count == 1, "6.6 File A: manager still holds exactly one job after commit")

            for _ in 0..<400 {
                if let job = manager.jobs.first(where: { $0.id == jobID }), job.status.isTerminal {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let finalJob = manager.jobs.first(where: { $0.id == jobID })
            check(finalJob?.status == .completed, "6.6 File A: job completes through the same UUID")

            let delivered = try? Data(contentsOf: destURL)
            check(delivered == fileA, "6.6 File A: delivered bytes equal the 2 MiB source payload")
            if let delivered {
                check(
                    sha256Hex(delivered) == sha256Hex(fileA),
                    "6.6 File A: SHA-256 of the final destination equals the source SHA-256"
                )
            } else {
                check(false, "6.6 File A: destination file is readable")
            }

            let verWire = Int64(finalJob?.metadata["verificationWireBytes"] ?? "-1") ?? -1
            let resWire = Int64(finalJob?.metadata["resumedWireBytes"] ?? "-1") ?? -1
            let offsetMeta = finalJob?.metadata["linkReplacementResumeOffset"] ?? "-1"
            check(offsetMeta == "524288", "6.6 File A: linkReplacementResumeOffset telemetry is 524288")
            check(verWire == Int64(1 + resumeOffset), "6.6 File A: verificationWireBytes is 1 + 524288 (\(verWire))")
            check(resWire == Int64(totalBytes - resumeOffset), "6.6 File A: resumedWireBytes is the 1572864-byte tail (\(resWire))")

            print("BENCHMARK File A: total=2097152 resumeOffset=\(commit.resumeOffset) verificationWireBytes=\(verWire) resumedWireBytes=\(resWire)")

            let historyText = (try? Data(contentsOf: historyURL)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let sidecarText = (try? Data(contentsOf: sidecarURL)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            check(!historyText.contains("benchSecret"), "6.6 File A: history JSON never stores the page capability secret")
            check(!historyText.contains("mirrorSecret"), "6.6 File A: history JSON never stores the mirror capability secret")
            check(
                !sidecarText.contains("benchSecret") && !sidecarText.contains("mirrorSecret"),
                "6.6 File A: .downdone-part.json sidecar never stores capability secrets"
            )
            let reloadedA = DownloadHistoryStore(fileURL: historyURL).load().first(where: { $0.id == jobID })
            check(
                reloadedA?.sourcePath.contains("share.example.test/page?id=bench") == true,
                "6.6 File A: sanitized history keeps the stable page id and drops the token"
            )
        } catch {
            check(false, "6.6 File A unexpected error: \(error)")
        }

        // MARK: - File B: mid-prefix byte flip must be rejected without mutating local data

        do {
            let historyURL = root.appendingPathComponent("benchmark-b-history.json")
            let destURL = root.appendingPathComponent("file-b.bin")
            let partURL = root.appendingPathComponent(".file-b.bin.downdone-part")
            let sidecarURL = partURL.appendingPathExtension("json")
            let originalSource = "https://expired.example.test/file-b.bin"

            try Data(fileA[0..<resumeOffset]).write(to: partURL)
            try JSONSerialization.data(withJSONObject: [
                "identity": "seeded-file-b",
                "etag": "\"old-b\""
            ]).write(to: sidecarURL)
            let prefixBefore = try Data(contentsOf: partURL)

            let jobID = UUID()
            var seeded = DownloadJob(
                id: jobID,
                accountID: "http",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .publicHTTP,
                sourcePath: originalSource,
                name: "file-b.bin",
                isDirectory: false,
                destinationURL: destURL,
                expectedSize: Int64(totalBytes),
                allowOverwrite: false
            )
            seeded.status = .paused
            seeded.bytesDownloaded = Int64(resumeOffset)
            try DownloadHistoryStore(fileURL: historyURL).save([seeded])

            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                publicEngine: PublicDownloadEngine(isAllowedDownloadURL: { url in
                    url.host == "127.0.0.1"
                }),
                serviceProvider: { _ in service }
            )

            let mirrorURL = URL(string: "http://127.0.0.1:\(port)/file-b.bin?token=mirrorSecret")!
            let verifier = DownloadLinkReplacementVerifier(
                allowLoopbackForTesting: true,
                resolveLink: { url in
                    ResolvedLink(
                        providerID: .http,
                        originalURL: url,
                        normalizedURL: url,
                        resourceType: .file,
                        name: "file-b.bin",
                        size: Int64(totalBytes),
                        metadata: [:],
                        availableActions: [.download],
                        payload: ["directURL": url.absoluteString]
                    )
                }
            )
            let preResolved = ResolvedLink(
                providerID: .http,
                originalURL: mirrorURL,
                normalizedURL: mirrorURL,
                resourceType: .file,
                name: "file-b.bin",
                size: Int64(totalBytes),
                metadata: [:],
                availableActions: [.download],
                payload: ["directURL": mirrorURL.absoluteString]
            )

            let sessionB = try await manager.verifyReplacementLink(
                jobID: jobID,
                candidateURLString: mirrorURL.absoluteString,
                preResolvedLink: preResolved,
                sourcePageURL: sourcePageURL,
                isCapabilitySecretURL: false,
                allowFullPrefixRead: true,
                verifier: verifier
            )
            if case .mismatch = sessionB.outcome {
                check(true, "6.6 File B: verification classifies mid-prefix byte flip as mismatch")
            } else {
                check(false, "6.6 File B: verification expected mismatch, got \(sessionB.outcome)")
            }

            var rejectedAsMismatch = false
            var rejectionDescription = "no error thrown"
            do {
                _ = try await manager.commitVerifiedReplacement(session: sessionB, autoResume: true)
            } catch let operationError as DownloadManager.LinkReplacementOperationError {
                rejectionDescription = "\(operationError)"
                if case .verificationRejected(let outcome) = operationError,
                   case .mismatch = outcome {
                    rejectedAsMismatch = true
                }
            } catch {
                rejectionDescription = "\(error)"
            }
            check(
                rejectedAsMismatch,
                "6.6 File B: mid-prefix byte flip auto-resume is rejected as a mismatch (\(rejectionDescription))"
            )

            let prefixAfter = try Data(contentsOf: partURL)
            check(prefixAfter == prefixBefore, "6.6 File B: local .downdone-part untouched byte-for-byte after rejection")
            check(
                manager.jobs.first(where: { $0.id == jobID })?.sourcePath == originalSource,
                "6.6 File B: in-memory job keeps the original source link"
            )

            let historyText = (try? Data(contentsOf: historyURL)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let reloadedB = DownloadHistoryStore(fileURL: historyURL).load().first(where: { $0.id == jobID })
            check(reloadedB?.sourcePath == originalSource, "6.6 File B: saved history still points at the original source link")
            check(!historyText.contains("benchSecret"), "6.6 File B: page capability secret never reaches history JSON")
            check(!historyText.contains("mirrorSecret"), "6.6 File B: mirror capability secret never reaches history JSON")
        } catch {
            check(false, "6.6 File B unexpected error: \(error)")
        }
    }

    private static func benchmarkPayload(bytes: Int, seed: UInt64) -> Data {
        var state = 0x9E37_79B9_7F4A_7C15 ^ (seed &* 0x0000_0100_0000_01B3)
        var out = [UInt8]()
        out.reserveCapacity(bytes)
        for _ in 0..<bytes {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            out.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        return Data(out)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct BenchmarkHTTPRoute {
    let payload: Data
    let etag: String?
    let statusCode: Int
}

private enum BenchmarkServerError: LocalizedError {
    case listenerUnavailable

    var errorDescription: String? {
        "Loopback benchmark listener is unavailable."
    }
}

private final class LoopbackBenchmarkHTTPServer: @unchecked Sendable {
    private let routes: [String: BenchmarkHTTPRoute]
    private let queue = DispatchQueue(label: "dd.stage6.benchmark.loopback")
    private var listener: NWListener?
    private(set) var boundPort: UInt16 = 0

    init(routes: [String: BenchmarkHTTPRoute]) throws {
        self.routes = routes
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        self.listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws {
        guard let listener else { throw BenchmarkServerError.listenerUnavailable }
        listener.newConnectionHandler = { [routes, queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                guard let data, let request = String(data: data, encoding: .utf8) else {
                    connection.cancel()
                    return
                }
                let response = LoopbackBenchmarkHTTPServer.response(for: request, routes: routes)
                var payload = Data(response.head.utf8)
                if !response.body.isEmpty {
                    payload.append(response.body)
                }
                connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.boundPort = listener.port?.rawValue ?? 0
                    continuation.resume()
                case .failed(let error):
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }

    private static func response(
        for request: String,
        routes: [String: BenchmarkHTTPRoute]
    ) -> (head: String, body: Data) {
        let lines = request.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let fields = requestLine.split(separator: " ")
        let method = fields.first.map { String($0) } ?? ""
        let target = fields.count > 1 ? String(fields[1]) : "/"
        let path = target
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map { String($0) } ?? target
        let sendsBody = method != "HEAD"

        guard method == "GET" || method == "HEAD" else {
            let body = Data("method not allowed".utf8)
            let head = headerBlock(
                statusCode: 405,
                reason: "Method Not Allowed",
                contentLength: body.count,
                etag: nil,
                contentRange: nil
            )
            return (head, sendsBody ? body : Data())
        }

        guard let route = routes[path] else {
            let body = Data("not found".utf8)
            let head = headerBlock(
                statusCode: 404,
                reason: "Not Found",
                contentLength: body.count,
                etag: nil,
                contentRange: nil
            )
            return (head, sendsBody ? body : Data())
        }

        guard route.statusCode == 200 else {
            let body = Data("forbidden".utf8)
            let head = headerBlock(
                statusCode: route.statusCode,
                reason: route.statusCode == 410 ? "Gone" : "Forbidden",
                contentLength: body.count,
                etag: nil,
                contentRange: nil
            )
            return (head, sendsBody ? body : Data())
        }

        let payload = route.payload
        let rangeLine = lines.first { $0.lowercased().hasPrefix("range:") }
        if let rangeLine,
           let range = byteRange(from: rangeLine, payloadCount: payload.count) {
            let body = Data(payload[range.start...range.end])
            let head = headerBlock(
                statusCode: 206,
                reason: "Partial Content",
                contentLength: body.count,
                etag: route.etag,
                contentRange: "bytes \(range.start)-\(range.end)/\(payload.count)"
            )
            return (head, sendsBody ? body : Data())
        }

        let head = headerBlock(
            statusCode: 200,
            reason: "OK",
            contentLength: payload.count,
            etag: route.etag,
            contentRange: nil
        )
        return (head, sendsBody ? payload : Data())
    }

    private static func byteRange(from headerLine: String, payloadCount: Int) -> (start: Int, end: Int)? {
        guard let equals = headerLine.firstIndex(of: "=") else { return nil }
        let spec = String(headerLine[headerLine.index(after: equals)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = Int(parts[0]),
              start >= 0,
              start < payloadCount else {
            return nil
        }
        let requestedEnd = parts[1].isEmpty ? (payloadCount - 1) : (Int(parts[1]) ?? (payloadCount - 1))
        let end = min(payloadCount - 1, max(start, requestedEnd))
        return (start, end)
    }

    private static func headerBlock(
        statusCode: Int,
        reason: String,
        contentLength: Int,
        etag: String?,
        contentRange: String?
    ) -> String {
        var head = "HTTP/1.1 \(statusCode) \(reason)\r\n"
        head += "Content-Length: \(contentLength)\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if let etag = etag {
            head += "ETag: \(etag)\r\n"
        }
        if let contentRange = contentRange {
            head += "Content-Range: \(contentRange)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        return head
    }
}
