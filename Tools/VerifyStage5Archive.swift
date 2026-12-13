import Foundation
import Network

@main
struct VerifyStage5Archive {
    static func main() async {
        do {
            try testVersionTokensAndCapabilities()
            try await testControlledHTTPProbeStartMidEndAndErrors()
            try await testRcloneCatHttpTrafficAudit()
            print("VSE PROVERKI STAGE 5.1 PROYDENY")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw NSError(domain: "VerifyStage5Archive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    static func testVersionTokensAndCapabilities() throws {
        let strong = RemoteVersionToken.fromHTTPHeaders(etag: "\"abc123\"", lastModified: "Wed, 21 Oct 2015 07:28:00 GMT", size: 1000)
        try expect(strong.isStrong && strong.kind == .strongETag, "Quoted HTTP ETag is strong")

        let weak = RemoteVersionToken.fromHTTPHeaders(etag: "W/\"abc123\"", lastModified: "Wed, 21 Oct 2015 07:28:00 GMT", size: 1000)
        try expect(!weak.isStrong && weak.kind == .weakOrFallback, "Weak ETag W/ is rejected")

        let noEtag = RemoteVersionToken.fromHTTPHeaders(etag: nil, lastModified: "Wed, 21 Oct 2015 07:28:00 GMT", size: 1000)
        try expect(!noEtag.isStrong, "HTTP without strong ETag is weak")

        let fallback = RemoteVersionToken.weakOrFallback("cloud")
        try expect(!fallback.isStrong, "Stub 'cloud' token is weak")

        let rcloneHash = RemoteVersionToken.fromRcloneMetadata(
            hashes: ["sha256": "deadbeef"],
            id: nil,
            modified: nil,
            size: 12345
        )
        try expect(rcloneHash.isStrong, "Rclone hash metadata produces strong version")

        let capsWeak = RemoteSourceCapabilities(
            exactSize: 1000,
            rangeSupport: .confirmed,
            tailReadSupported: true,
            versionToken: weak,
            efficiencyVerified: true,
            reason: nil
        )
        try expect(!capsWeak.supportsSelectiveArchiveRead, "Weak version disables selective archive read")
        print("OK: version token strength & capability gating")
    }

    static func testControlledHTTPProbeStartMidEndAndErrors() async throws {
        let payload = Data((0..<8192).map { UInt8(($0 * 41) & 0xFF) })
        let serverState = ControlledServerState(payload: payload)
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-stage5-http")

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                guard !once.markIfFirst() else { return }
                if case .ready = state, let port = listener.port?.rawValue {
                    continuation.resume(returning: port)
                } else if case .failed(let error) = state {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    serverState.recordRequest(firstLine)

                    let etag = serverState.currentETag
                    if firstLine.contains("/weak.zip") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nAccept-Ranges: bytes\r\nETag: W/\"weak\"\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if firstLine.contains("/bad-cr.zip") {
                        if firstLine.hasPrefix("HEAD ") {
                            let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nAccept-Ranges: bytes\r\nETag: \"badcr\"\r\nConnection: close\r\n\r\n"
                            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        } else {
                            let resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes 0-0/\(payload.count)\r\nETag: \"badcr\"\r\nConnection: close\r\n\r\nX"
                            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        }
                        return
                    }
                    if firstLine.contains("/truncated.zip") {
                        let resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: 5\r\nContent-Range: bytes 0-99/\(payload.count)\r\nETag: \"trunc\"\r\nConnection: close\r\n\r\nSHORT"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                            queue.asyncAfter(deadline: .now() + 0.2) { conn.cancel() }
                        })
                        return
                    }
                    if firstLine.contains("/ignore.zip") {
                        let chunk = String(repeating: "Z", count: 2048)
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: 9000000\r\nConnection: close\r\n\r\n\(chunk)"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                            queue.asyncAfter(deadline: .now() + 1) { conn.cancel() }
                        })
                        return
                    }

                    if firstLine.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }

                    if let rangeLine = req.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) {
                        let rangeSpec = rangeLine.split(separator: ":", maxSplits: 1)[1]
                            .trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "bytes=", with: "")
                        let parts = rangeSpec.split(separator: "-")
                        if parts.count == 2,
                           let start = Int(parts[0]),
                           let rawEnd = Int(parts[1]),
                           start >= 0,
                           start < payload.count {
                            let end = min(rawEnd, payload.count - 1)
                            let slice = payload.subdata(in: start..<(end + 1))
                            let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                            var out = Data(header.utf8)
                            out.append(slice)
                            serverState.addBytesSent(Int64(slice.count))
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }

                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let capCache = RemoteCapabilityCache()
        let reader = RemoteFileReader(capabilityCache: capCache)
        let goodTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/good.zip")!,
            accountID: "http-good",
            allowLoopbackForTesting: true
        )

        let probed = try await reader.probeArchiveCapabilities(goodTarget)
        try expect(probed.capabilities.supportsSelectiveArchiveRead, "HTTP server supporting 206 + strong ETag confirms selective read")
        try expect(probed.size == Int64(payload.count), "Exact size known")

        let startRead = try await reader.readRange(
            goodTarget,
            offset: 0,
            length: 64,
            maxBytes: 1024,
            expectedVersion: probed.versionToken,
            expectedTotalSize: probed.size,
            requireExactPartial: true
        )
        let midRead = try await reader.readRange(
            goodTarget,
            offset: 4000,
            length: 128,
            maxBytes: 1024,
            expectedVersion: probed.versionToken,
            expectedTotalSize: probed.size,
            requireExactPartial: true
        )
        let endRead = try await reader.readRange(
            goodTarget,
            offset: 8000,
            length: 192,
            maxBytes: 1024,
            expectedVersion: probed.versionToken,
            expectedTotalSize: probed.size,
            requireExactPartial: true
        )
        try expect(startRead.data == payload.subdata(in: 0..<64), "Start range exact")
        try expect(midRead.data == payload.subdata(in: 4000..<4128), "Middle range exact")
        try expect(endRead.data == payload.subdata(in: 8000..<8192), "End range exact")
        try expect(serverState.totalBytesSent == 385, "Only 1 (probe) + 64 + 128 + 192 = 385 bytes sent by server")

        // Same-size file replacement (only strong ETag changes)
        serverState.setETag("\"v2-same-size\"")
        do {
            _ = try await reader.readRange(
                goodTarget,
                offset: 0,
                length: 16,
                maxBytes: 1024,
                expectedVersion: probed.versionToken,
                expectedTotalSize: probed.size,
                requireExactPartial: true
            )
            try expect(false, "Version mismatch expected when ETag changes with same size")
        } catch PreviewError.versionMismatch {
            // expected
        }

        // Weak ETag fails capability probe
        let weakTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/weak.zip")!,
            accountID: "http-weak",
            allowLoopbackForTesting: true
        )
        let weakMeta = try await reader.probeArchiveCapabilities(weakTarget)
        try expect(!weakMeta.capabilities.supportsSelectiveArchiveRead, "Weak ETag cannot enable selective ZIP")

        // Bad Content-Range fails capability probe
        let badCRTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/bad-cr.zip")!,
            accountID: "http-badcr",
            allowLoopbackForTesting: true
        )
        let badCRMeta = try await reader.probeArchiveCapabilities(badCRTarget)
        try expect(!badCRMeta.capabilities.supportsSelectiveArchiveRead && badCRMeta.rangeSupport == .unsupported, "Bad Content-Range marks unsupported")

        // Truncated 206 body fails with truncatedResponse
        let truncTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/truncated.zip")!,
            accountID: "http-trunc",
            allowLoopbackForTesting: true
        )
        do {
            _ = try await reader.readRange(truncTarget, offset: 0, length: 100, maxBytes: 1024, requireExactPartial: true)
            try expect(false, "Truncated body must fail")
        } catch PreviewError.truncatedResponse {
            // expected
        }

        // Ignored Range (200 OK full body) aborts immediately and caches unsupported
        let ignoreTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/ignore.zip")!,
            accountID: "http-ignore",
            allowLoopbackForTesting: true
        )
        do {
            _ = try await reader.readRange(ignoreTarget, offset: 100, length: 64, maxBytes: 1024, requireExactPartial: true)
            try expect(false, "Ignored range 200 OK must abort")
        } catch PreviewError.rangeIgnoredFullResponse {
            // expected
        }
        print("OK: controlled HTTP start/mid/end, 200 abort, bad Content-Range, truncated, weak ETag, same-size version mismatch (wire bytes=\(serverState.totalBytesSent))")
    }

    static func testRcloneCatHttpTrafficAudit() async throws {
        guard let rclonePath = ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            print("SKIP: rclone binary not installed at standard path")
            return
        }

        let totalSize = 512 * 1024
        let testBlob = Data((0..<totalSize).map { UInt8(($0 * 13 + 7) & 0xFF) })
        let state = ControlledServerState(payload: testBlob)
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-rclone-audit")

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { stateChange in
                guard !once.markIfFirst() else { return }
                if case .ready = stateChange, let port = listener.port?.rawValue {
                    continuation.resume(returning: port)
                } else if case .failed(let error) = stateChange {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    state.recordRequest(firstLine)

                    if firstLine.hasPrefix("GET / ") || firstLine.hasPrefix("HEAD / ") {
                        let html = "<a href=\"archive.zip\">archive.zip</a>"
                        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n" + (firstLine.hasPrefix("HEAD ") ? "" : html)
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if firstLine.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(testBlob.count)\r\nAccept-Ranges: bytes\r\nETag: \"audit-1\"\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if let rangeLine = req.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) {
                        let rangeSpec = rangeLine.split(separator: ":", maxSplits: 1)[1]
                            .trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "bytes=", with: "")
                        let parts = rangeSpec.split(separator: "-")
                        if parts.count == 2, let start = Int(parts[0]) {
                            let rawEnd = parts[1].isEmpty ? (testBlob.count - 1) : (Int(parts[1]) ?? (testBlob.count - 1))
                            let end = min(rawEnd, testBlob.count - 1)
                            let slice = testBlob.subdata(in: start..<(end + 1))
                            let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(testBlob.count)\r\nETag: \"audit-1\"\r\nConnection: close\r\n\r\n"
                            var out = Data(header.utf8)
                            out.append(slice)
                            state.addBytesSent(Int64(slice.count))
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    let header = "HTTP/1.1 200 OK\r\nContent-Length: \(testBlob.count)\r\nETag: \"audit-1\"\r\nConnection: close\r\n\r\n"
                    var out = Data(header.utf8)
                    out.append(testBlob)
                    state.addBytesSent(Int64(testBlob.count))
                    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let emptyConf = FileManager.default.temporaryDirectory.appendingPathComponent("empty-rclone-\(UUID().uuidString).conf")
        try "".write(to: emptyConf, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: emptyConf) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: rclonePath)
        proc.arguments = [
            "--config", emptyConf.path,
            "--http-url", "http://127.0.0.1:\(port)",
            "cat",
            ":http:archive.zip",
            "--offset", "123456",
            "--count", "65536"
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        try expect(proc.terminationStatus == 0, "rclone cat exited \(proc.terminationStatus): \(String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        try expect(stdoutData.count == 65536, "rclone cat output == 65536")
        try expect(stdoutData == testBlob.subdata(in: 123456..<(123456 + 65536)), "rclone cat bytes match slice")
        print("OK: real rclone cat --offset 123456 --count 65536 audit -> server wire bytes sent: \(state.totalBytesSent) (requests=\(state.requestCount))")
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func markIfFirst() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasDone = done
        done = true
        return wasDone
    }
}

private final class ControlledServerState: @unchecked Sendable {
    private let lock = NSLock()
    let payload: Data
    private var _etag = "\"strong-v1\""
    private var _bytesSent: Int64 = 0
    private var _requests: [String] = []

    init(payload: Data) {
        self.payload = payload
    }

    var currentETag: String {
        lock.lock(); defer { lock.unlock() }
        return _etag
    }

    func setETag(_ newTag: String) {
        lock.lock()
        _etag = newTag
        lock.unlock()
    }

    func addBytesSent(_ count: Int64) {
        lock.lock()
        _bytesSent += count
        lock.unlock()
    }

    func recordRequest(_ line: String) {
        lock.lock()
        _requests.append(line)
        lock.unlock()
    }

    var totalBytesSent: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _bytesSent
    }

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _requests.count
    }
}
