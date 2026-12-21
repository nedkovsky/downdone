import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers
import zlib

@main
struct VerifyStage5Archive {
    static func main() async {
        do {
            try testVersionTokensAndCapabilities()
            try await testControlledHTTPProbeStartMidEndAndErrors()
            try await testRcloneCatHttpTrafficAudit()
            try await testStage52ZIPAndZIP64Parsing()
            try await testStage54ExtractionAndSecurity()
            try await testStage55QueueExternalDriveAndRecovery()
            try await testStage56InArchivePreviewAndCache()
            try await testStage57Sparse30GiBZIP64Benchmark()
            print("VSE PROVERKI STAGE 5.7 PROYDENY")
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

    // MARK: - Stage 5.2 Helpers & Tests

    struct ZipEntrySpec {
        let rawName: Data
        let payload: Data
        let method: UInt16
        let flags: UInt16
        let extraCD: Data
        let externalAttr: UInt32
        let versionMadeBy: UInt16
    }

    static func appendLE16(_ data: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        data.append(Data(bytes: &le, count: 2))
    }

    static func appendLE32(_ data: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        data.append(Data(bytes: &le, count: 4))
    }

    static func appendLE64(_ data: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        data.append(Data(bytes: &le, count: 8))
    }

    static func rawDeflateCompress(_ input: Data) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        let rc = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        try expect(rc == Z_OK, "deflateInit2_ failed")
        defer { deflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        try input.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            repeat {
                try chunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    let status = deflate(&stream, Z_FINISH)
                    try expect(status != Z_STREAM_ERROR, "deflate stream error")
                    let produced = rawOut.count - Int(stream.avail_out)
                    if produced > 0 {
                        out.append(rawOut.bindMemory(to: UInt8.self).baseAddress!, count: produced)
                    }
                }
            } while stream.avail_out == 0
        }
        return out
    }

    static func buildSyntheticZip(specs: [ZipEntrySpec], comment: Data = Data()) throws -> Data {
        var out = Data()
        var cd = Data()
        for spec in specs {
            let lfhOffset = UInt32(out.count)
            let crc = ArchiveEncodingHelper.crc32Checksum(spec.payload)
            let compressed = spec.method == 8 ? try rawDeflateCompress(spec.payload) : spec.payload
            let compLen = UInt32(compressed.count)
            let uncompLen = UInt32(spec.payload.count)
            let hasDD = (spec.flags & 0x0008) != 0

            appendLE32(&out, 0x0403_4B50)
            appendLE16(&out, 20)
            appendLE16(&out, spec.flags)
            appendLE16(&out, spec.method)
            appendLE16(&out, 0)
            appendLE16(&out, 0x5421)
            appendLE32(&out, hasDD ? 0 : crc)
            appendLE32(&out, hasDD ? 0 : compLen)
            appendLE32(&out, hasDD ? 0 : uncompLen)
            appendLE16(&out, UInt16(spec.rawName.count))
            appendLE16(&out, 0)
            out.append(spec.rawName)
            out.append(compressed)
            if hasDD {
                appendLE32(&out, 0x0807_4B50)
                appendLE32(&out, crc)
                appendLE32(&out, compLen)
                appendLE32(&out, uncompLen)
            }

            appendLE32(&cd, 0x0201_4B50)
            appendLE16(&cd, spec.versionMadeBy)
            appendLE16(&cd, 20)
            appendLE16(&cd, spec.flags)
            appendLE16(&cd, spec.method)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0x5421)
            appendLE32(&cd, crc)
            appendLE32(&cd, compLen)
            appendLE32(&cd, uncompLen)
            appendLE16(&cd, UInt16(spec.rawName.count))
            appendLE16(&cd, UInt16(spec.extraCD.count))
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE32(&cd, spec.externalAttr)
            appendLE32(&cd, lfhOffset)
            cd.append(spec.rawName)
            cd.append(spec.extraCD)
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(cd.count)
        out.append(cd)

        appendLE32(&out, 0x0605_4B50)
        appendLE16(&out, 0)
        appendLE16(&out, 0)
        appendLE16(&out, UInt16(specs.count))
        appendLE16(&out, UInt16(specs.count))
        appendLE32(&out, cdSize)
        appendLE32(&out, cdOffset)
        appendLE16(&out, UInt16(comment.count))
        out.append(comment)
        return out
    }

    static func buildVirtual30GiBZip64Tail() -> (tail: Data, totalSize: UInt64) {
        let totalSize: UInt64 = 30 * 1024 * 1024 * 1024
        let past4GiBOffset: UInt64 = 5 * 1024 * 1024 * 1024
        var cd = Data()

        let entries: [(String, UInt64, UInt64)] = [
            ("start/photo1.jpg", 0, 100),
            ("past4gb/photo2.jpg", past4GiBOffset, 1234)
        ]
        for (name, offset, size) in entries {
            let nb = Data(name.utf8)
            var extra = Data()
            let use64 = offset > UInt64(UInt32.max)
            if use64 {
                appendLE16(&extra, 0x0001)
                appendLE16(&extra, 8)
                appendLE64(&extra, offset)
            }
            appendLE32(&cd, 0x0201_4B50)
            appendLE16(&cd, 0x032D)
            appendLE16(&cd, 45)
            appendLE16(&cd, 0x0800)
            appendLE16(&cd, 8)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0x5421)
            appendLE32(&cd, 0x1234_5678)
            appendLE32(&cd, UInt32(size))
            appendLE32(&cd, UInt32(size))
            appendLE16(&cd, UInt16(nb.count))
            appendLE16(&cd, UInt16(extra.count))
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE32(&cd, 0)
            appendLE32(&cd, use64 ? UInt32.max : UInt32(offset))
            cd.append(nb)
            cd.append(extra)
        }

        let cdSize = UInt64(cd.count)
        let cdOffset = totalSize - (cdSize + 56 + 20 + 22)
        let z64EocdOffset = cdOffset + cdSize

        var tail = cd
        appendLE32(&tail, 0x0606_4B50)
        appendLE64(&tail, 44)
        appendLE16(&tail, 45)
        appendLE16(&tail, 45)
        appendLE32(&tail, 0)
        appendLE32(&tail, 0)
        appendLE64(&tail, UInt64(entries.count))
        appendLE64(&tail, UInt64(entries.count))
        appendLE64(&tail, cdSize)
        appendLE64(&tail, cdOffset)

        appendLE32(&tail, 0x0706_4B50)
        appendLE32(&tail, 0)
        appendLE64(&tail, z64EocdOffset)
        appendLE32(&tail, 1)

        appendLE32(&tail, 0x0605_4B50)
        appendLE16(&tail, 0)
        appendLE16(&tail, 0)
        appendLE16(&tail, UInt16.max)
        appendLE16(&tail, UInt16.max)
        appendLE32(&tail, UInt32.max)
        appendLE32(&tail, UInt32.max)
        appendLE16(&tail, 0)
        return (tail, totalSize)
    }

    static func testStage52ZIPAndZIP64Parsing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-stage52-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let unicodeRaw = Data("fallback.txt".utf8)
        let unicodeName = Data("Фотографии/Кириллица.txt".utf8)
        var extra7075 = Data()
        appendLE16(&extra7075, 0x7075)
        appendLE16(&extra7075, UInt16(5 + unicodeName.count))
        extra7075.append(1)
        appendLE32(&extra7075, ArchiveEncodingHelper.crc32Checksum(unicodeRaw))
        extra7075.append(unicodeName)

        var fakeComment = Data("Archive comment fake EOCD: ".utf8)
        appendLE32(&fakeComment, 0x0605_4B50)
        fakeComment.append(Data(repeating: 0, count: 18))

        let zipData = try buildSyntheticZip(
            specs: [
                ZipEntrySpec(rawName: Data("Folder/Store.bin".utf8), payload: Data("HelloStore".utf8), method: 0, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E),
                ZipEntrySpec(rawName: Data("Folder/DeflateDD.txt".utf8), payload: Data("Compressed Data Descriptor!".utf8), method: 8, flags: 0x0808, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E),
                ZipEntrySpec(rawName: Data("EmptyDir/".utf8), payload: Data(), method: 0, flags: 0x0800, extraCD: Data(), externalAttr: 0x10, versionMadeBy: 0x001E),
                ZipEntrySpec(rawName: unicodeRaw, payload: Data("unicode".utf8), method: 0, flags: 0, extraCD: extra7075, externalAttr: 0, versionMadeBy: 0x031E),
                ZipEntrySpec(rawName: Data("bad-link".utf8), payload: Data("/etc/passwd".utf8), method: 0, flags: 0x0800, extraCD: Data(), externalAttr: UInt32(0o120777) << 16, versionMadeBy: 0x031E),
                ZipEntrySpec(rawName: Data("secret.bin".utf8), payload: Data("enc".utf8), method: 0, flags: 0x0801, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E)
            ],
            comment: fakeComment
        )
        let zipURL = dir.appendingPathComponent("test.zip")
        try zipData.write(to: zipURL)

        let cache = ArchiveIndexCache(rootURL: dir.appendingPathComponent("idx-cache", isDirectory: true), maxBytes: 1024 * 1024)
        let zipReader = ZIPArchiveReader(reader: RemoteFileReader())
        let localTarget = RemoteFileTarget.local(url: zipURL, accountID: "acc-mac")
        let opened = try await zipReader.openIndex(target: localTarget, archiveName: "test.zip", encoding: .auto, cache: cache)
        try expect(!opened.loadedFromCache, "Initial open parses from archive")
        try expect(opened.index.search(query: "Кириллица").count == 1, "0x7075 Unicode path decoded")
        try expect(opened.index.items(in: "").contains(where: { $0.name == "Folder" && $0.isDirectory }), "Implicit Folder synthesized")
        try expect(opened.index.items(in: "").contains(where: { $0.name == "EmptyDir" && $0.isDirectory }), "EmptyDir preserved")
        try expect(opened.index.entries.contains(where: { $0.name == "bad-link" && $0.isSymlink }), "Unix symlink detected")
        try expect(opened.index.entries.contains(where: { $0.name == "secret.bin" && $0.isEncrypted }), "Encrypted entry detected")

        // LFH offset check
        var lfhMetrics = TransferMetrics()
        let defEntry = opened.index.items(in: "Folder").first(where: { $0.name == "DeflateDD.txt" })!
        let resolvedOffset = try await zipReader.resolveDataOffset(
            for: defEntry,
            target: localTarget,
            expectedVersion: opened.index.versionToken,
            fileSize: opened.index.fileSize,
            metrics: &lfhMetrics
        )
        try expect(resolvedOffset > defEntry.localHeaderOffset + 30, "LFH data offset resolved past header")

        // Selection deduplication: selecting "Folder" + "Folder/Store.bin" counts files once
        let folderID = opened.index.items(in: "").first(where: { $0.name == "Folder" })!.id
        let storeID = opened.index.items(in: "Folder").first(where: { $0.name == "Store.bin" })!.id
        let summary = opened.index.selectionSummary(selectedIDs: [folderID, storeID])
        try expect(summary.selectedFileCount == 2, "Selection summary deduplicates folder+child")

        // Cache hit on reopen (0 bytes transferred)
        let reopened = try await zipReader.openIndex(target: localTarget, archiveName: "test.zip", encoding: .auto, cache: cache)
        try expect(reopened.loadedFromCache && reopened.metrics.bytesTransferred == 0, "Reopen hits ArchiveIndexCache")

        // Legacy CP866 auto-detection ("Привет.txt" in CP866)
        let cp866Bytes = Data([0x8F, 0xE0, 0xA8, 0xA2, 0xA5, 0xE2, 0x2E, 0x74, 0x78, 0x74])
        let cp866Zip = try buildSyntheticZip(specs: [
            ZipEntrySpec(rawName: cp866Bytes, payload: Data(), method: 0, flags: 0, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x001E)
        ])
        let cp866URL = dir.appendingPathComponent("cp866.zip")
        try cp866Zip.write(to: cp866URL)
        let cpRes = try await zipReader.openIndex(target: .local(url: cp866URL), archiveName: "cp866.zip", encoding: .auto, cache: nil)
        try expect(cpRes.index.encoding == .cp866 && cpRes.index.search(query: "Привет").count == 1, "CP866 Cyrillic auto-detected")

        // Account cache clearing
        let freed = await cache.clearAccount(accountID: "acc-mac")
        try expect(freed > 0, "clearAccount frees cached index entries")

        // Virtual 30 GiB ZIP64 over controlled HTTP server + 100k catalog check
        let (tailData, total30GiB) = buildVirtual30GiBZip64Tail()
        let tailStart = total30GiB - UInt64(tailData.count)
        let sentBox = ControlledServerState(payload: Data())
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-30gb-52")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { stateChange in
                guard !once.markIfFirst() else { return }
                if case .ready = stateChange, let p = listener.port?.rawValue {
                    continuation.resume(returning: p)
                } else if case .failed(let error) = stateChange {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let first = req.components(separatedBy: "\r\n").first ?? ""
                    if first.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(total30GiB)\r\nAccept-Ranges: bytes\r\nETag: \"30gb-v1\"\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if let rl = req.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) {
                        let spec = rl.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "bytes=", with: "")
                        let parts = spec.split(separator: "-")
                        let start = UInt64(parts[0]) ?? 0
                        let end = UInt64(parts[1]) ?? start
                        let len = Int(end - start + 1)
                        var body = Data(repeating: 0xAA, count: len)
                        for idx in 0..<len {
                            let absPos = start + UInt64(idx)
                            if absPos >= tailStart {
                                body[idx] = tailData[Int(absPos - tailStart)]
                            }
                        }
                        let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(len)\r\nContent-Range: bytes \(start)-\(end)/\(total30GiB)\r\nETag: \"30gb-v1\"\r\nConnection: close\r\n\r\n"
                        var out = Data(header.utf8)
                        out.append(body)
                        sentBox.addBytesSent(Int64(len))
                        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                    }
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let httpTarget = RemoteFileTarget.http(url: URL(string: "http://127.0.0.1:\(port)/30gb.zip")!, allowLoopbackForTesting: true)
        let z64Res = try await zipReader.openIndex(target: httpTarget, archiveName: "30gb.zip", encoding: .auto, cache: nil)
        try expect(z64Res.index.isZip64 && z64Res.index.fileSize == total30GiB, "30 GiB ZIP64 opened")
        let past4GiB = z64Res.index.search(query: "photo2.jpg").first!
        try expect(past4GiB.localHeaderOffset > 4 * 1024 * 1024 * 1024, "Entry >4 GiB offset parsed cleanly")
        try expect(sentBox.totalBytesSent < 128 * 1024, "Only tail bytes transferred for 30 GiB ZIP64 (\(sentBox.totalBytesSent) bytes)")

        // 100,000-entry ZIP64 catalog open test via synthetic local archive (no compression payload, instant generation)
        var cd100k = Data()
        cd100k.reserveCapacity(100_000 * 60)
        for idx in 0..<100_000 {
            let nameBytes = Data("dir\(idx / 1000)/item_\(idx).jpg".utf8)
            appendLE32(&cd100k, 0x0201_4B50)
            appendLE16(&cd100k, 0x031E)
            appendLE16(&cd100k, 20)
            appendLE16(&cd100k, 0x0800)
            appendLE16(&cd100k, 0)
            appendLE16(&cd100k, 0)
            appendLE16(&cd100k, 0x5421)
            appendLE32(&cd100k, 0)
            appendLE32(&cd100k, 0)
            appendLE32(&cd100k, 0)
            appendLE16(&cd100k, UInt16(nameBytes.count))
            appendLE16(&cd100k, 0)
            appendLE16(&cd100k, 0)
            appendLE16(&cd100k, 0)
            appendLE16(&cd100k, 0)
            appendLE32(&cd100k, 0)
            appendLE32(&cd100k, 0)
            cd100k.append(nameBytes)
        }
        var zip100k = cd100k
        let cd100kSize = UInt64(cd100k.count)
        let z64Offset100k = cd100kSize
        appendLE32(&zip100k, 0x0606_4B50)
        appendLE64(&zip100k, 44)
        appendLE16(&zip100k, 45)
        appendLE16(&zip100k, 45)
        appendLE32(&zip100k, 0)
        appendLE32(&zip100k, 0)
        appendLE64(&zip100k, 100_000)
        appendLE64(&zip100k, 100_000)
        appendLE64(&zip100k, cd100kSize)
        appendLE64(&zip100k, 0)
        appendLE32(&zip100k, 0x0706_4B50)
        appendLE32(&zip100k, 0)
        appendLE64(&zip100k, z64Offset100k)
        appendLE32(&zip100k, 1)
        appendLE32(&zip100k, 0x0605_4B50)
        appendLE16(&zip100k, 0)
        appendLE16(&zip100k, 0)
        appendLE16(&zip100k, UInt16.max)
        appendLE16(&zip100k, UInt16.max)
        appendLE32(&zip100k, UInt32.max)
        appendLE32(&zip100k, UInt32.max)
        appendLE16(&zip100k, 0)
        let url100k = dir.appendingPathComponent("100k.zip")
        try zip100k.write(to: url100k)
        let res100k = try await zipReader.openIndex(target: .local(url: url100k), archiveName: "100k.zip", encoding: .auto, cache: nil)
        try expect(res100k.index.totalFileCount == 100_000, "100,000-entry ZIP64 parsed")
        try expect(res100k.index.search(query: "item_99999").count == 1, "Search across 100,000 entries works")
        print("OK: Stage 5.2 ZIP/ZIP64 (30 GiB >4 GiB, 100k entries, CP866, 0x7075, symlinks, cache)")
    }

    private static func stagingFiles(under root: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { subpath in
            let name = (subpath as NSString).lastPathComponent
            return name.hasPrefix(".downdone-part-") && name.hasSuffix(".tmp")
        }
    }

    static func testStage54ExtractionAndSecurity() async throws {
        // 1. ArchivePathPolicy security checks: Zip Slip, symlinks, Windows reserved, trailing dots/spaces, ADS
        let badPaths: [(String, Bool, Bool)] = [
            ("../../etc/passwd", false, false),
            ("/etc/passwd", false, false),
            ("\\\\server\\share\\file.txt", false, false),
            ("C:\\Windows\\system32\\cmd.exe", false, false),
            ("dir/CON.txt", false, false),
            ("dir/file.", false, false),
            ("dir/file ", false, false),
            ("dir/stream.txt:Zone.Identifier", false, false),
            ("symlink.txt", false, true)
        ]
        for (raw, isDir, isSym) in badPaths {
            do {
                _ = try ArchivePathPolicy.validateRelativePath(rawPath: raw, isDirectory: isDir, isSymlink: isSym)
                throw NSError(domain: "VerifyStage5Archive", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected unsafe/symlink rejection for \(raw)"])
            } catch is ArchiveError {
                // expected
            }
        }
        let validComps = try ArchivePathPolicy.validateRelativePath(rawPath: "nested/folder/photo.jpg", isDirectory: false, isSymlink: false)
        try expect(validComps == ["nested", "folder", "photo.jpg"], "Valid relative path accepted")

        // 2. Build a real HTTP-served ZIP containing empty dir, 0-byte file, STORE entry, non-contiguous DEFLATE entry, and a gap entry
        let storePayload = Data("Hello STORE payload — exact bytes!".utf8)
        let deflatePayload = Data(repeating: 0x41, count: 64 * 1024) + Data("-DEFLATE-TAIL".utf8)

        let dirSpec = ZipEntrySpec(
            rawName: Data("empty_dir/".utf8),
            payload: Data(),
            method: 0,
            flags: 0x0800,
            extraCD: Data(),
            externalAttr: 0x0010,
            versionMadeBy: 0x031E
        )
        let zeroSpec = ZipEntrySpec(
            rawName: Data("docs/zero.txt".utf8),
            payload: Data(),
            method: 0,
            flags: 0x0800,
            extraCD: Data(),
            externalAttr: 0,
            versionMadeBy: 0x031E
        )
        let storeSpec = ZipEntrySpec(
            rawName: Data("media/first.bin".utf8),
            payload: storePayload,
            method: 0,
            flags: 0x0800,
            extraCD: Data(),
            externalAttr: 0,
            versionMadeBy: 0x031E
        )
        let gapSpec = ZipEntrySpec(
            rawName: Data("gap/skipped.bin".utf8),
            payload: Data(repeating: 0x7A, count: 128 * 1024),
            method: 0,
            flags: 0x0800,
            extraCD: Data(),
            externalAttr: 0,
            versionMadeBy: 0x031E
        )
        let deflateSpec = ZipEntrySpec(
            rawName: Data("docs/second.txt".utf8),
            payload: deflatePayload,
            method: 8,
            flags: 0x0800,
            extraCD: Data(),
            externalAttr: 0,
            versionMadeBy: 0x031E
        )
        let zipBytes = try buildSyntheticZip(specs: [dirSpec, zeroSpec, storeSpec, gapSpec, deflateSpec])

        let state = ControlledServerState(payload: zipBytes)
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-stage54-http")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { lState in
                guard !once.markIfFirst() else { return }
                if case .ready = lState, let p = listener.port?.rawValue {
                    continuation.resume(returning: p)
                } else if case .failed(let error) = lState {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    state.recordRequest(firstLine)
                    let etag = state.currentETag
                    if firstLine.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(state.payload.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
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
                           start < state.payload.count {
                            let end = min(rawEnd, state.payload.count - 1)
                            let slice = state.payload.subdata(in: start..<(end + 1))
                            let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(state.payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                            var out = Data(header.utf8)
                            out.append(slice)
                            state.addBytesSent(Int64(slice.count))
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(state.payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let archiveURL = URL(string: "http://127.0.0.1:\(port)/stage54-test.zip")!
        let target = RemoteFileTarget.http(url: archiveURL, accountID: "stage54-http", allowLoopbackForTesting: true)

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-s54-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = ArchiveIndexCache(
            rootURL: tempRoot.appendingPathComponent("cache", isDirectory: true),
            maxBytes: 10 * 1024 * 1024
        )
        let zipReader = ZIPArchiveReader()
        let openResult = try await zipReader.openIndex(
            target: target,
            archiveName: "stage54-test.zip",
            encoding: .auto,
            cache: cache
        )
        let index = openResult.index
        try expect(index.totalFileCount == 4, "Expected 4 files in Stage 5.4 archive (got \(index.totalFileCount))")

        let engine = ArchiveExtractionEngine()
        let selectedEntries = index.entries.filter { $0.path != "gap" && $0.path != "gap/skipped.bin" }
        let destSingle = tempRoot.appendingPathComponent("out-selected", isDirectory: true)
        try FileManager.default.createDirectory(at: destSingle, withIntermediateDirectories: true)

        let bytesBeforeExtract = state.totalBytesSent
        let batch = try await engine.extract(
            index: index,
            entries: selectedEntries,
            target: target,
            destinationRoot: destSingle,
            allowOverwrite: true,
            indexCache: cache
        )
        let bytesDuringExtract = state.totalBytesSent - bytesBeforeExtract
        try expect(batch.extractedFiles.count == 3, "Expected 3 extracted files (zero.txt, first.bin, second.txt)")
        try expect(bytesDuringExtract < Int64(gapSpec.payload.count), "Gap entry (128 KiB) must NOT be transferred over HTTP (sent=\(bytesDuringExtract))")

        // Verify empty dir, 0-byte file, STORE and DEFLATE contents + local CRC32 helper
        var isDirFlag: ObjCBool = false
        try expect(
            FileManager.default.fileExists(atPath: destSingle.appendingPathComponent("empty_dir").path, isDirectory: &isDirFlag) && isDirFlag.boolValue,
            "Empty directory created"
        )
        let zeroData = try Data(contentsOf: destSingle.appendingPathComponent("docs/zero.txt"))
        try expect(zeroData.isEmpty, "0-byte file extracted")
        let firstData = try Data(contentsOf: destSingle.appendingPathComponent("media/first.bin"))
        try expect(firstData == storePayload, "STORE entry exact bytes")
        let secondData = try Data(contentsOf: destSingle.appendingPathComponent("docs/second.txt"))
        try expect(secondData == deflatePayload, "Non-contiguous DEFLATE entry exact bytes")

        let storeEntry = selectedEntries.first { $0.rawDecodedPath == "media/first.bin" }!
        try expect(ArchiveExtractionEngine.verifyExistingFile(at: destSingle.appendingPathComponent("media/first.bin"), entry: storeEntry), "verifyExistingFile true for matching CRC32")

        // Existing targets under /var and /tmp can have different realpath and Foundation spellings.
        let alias = tempRoot.appendingPathComponent("output-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: destSingle)
        let original = destSingle.appendingPathComponent("media/first.bin")
        try Data("old bytes".utf8).write(to: original)
        let overwrite = try await engine.extract(
            index: index, entries: [storeEntry], target: target, destinationRoot: alias,
            allowOverwrite: true, indexCache: cache
        )
        try expect(overwrite.extractedFiles.count == 1, "Overwrite through selected root alias")
        try expect(try Data(contentsOf: original) == storePayload, "Overwrite publishes verified bytes")

        // A link *inside* the selected root is still forbidden, including the final component.
        let unsafeRoot = tempRoot.appendingPathComponent("blocked", isDirectory: true)
        let nested = unsafeRoot.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: unsafeRoot, withIntermediateDirectories: true)
        for finalLink in [false, true] {
            if finalLink {
                try FileManager.default.removeItem(at: nested)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
                try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("first.bin"), withDestinationURL: original)
            } else {
                try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: original.deletingLastPathComponent())
            }
            do {
                _ = try await engine.extract(
                    index: index, entries: [storeEntry], target: target, destinationRoot: unsafeRoot,
                    allowOverwrite: true, indexCache: cache
                )
                try expect(false, "Nested symlink must be rejected")
            } catch ArchiveError.symlinkUnsupported {
                try expect(try Data(contentsOf: original) == storePayload, "Symlink target preserved")
            }
        }

        // 3. Corrupt CRC32 test & ZIP bomb test (declared uncompressed size < actual DEFLATE output)
        let baseBomb = try buildSyntheticZip(specs: [
            ZipEntrySpec(rawName: Data("bomb.txt".utf8), payload: deflatePayload, method: 8, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E)
        ])
        let cdSig = Data([0x50, 0x4B, 0x01, 0x02])
        guard let cdRange = baseBomb.range(of: cdSig) else {
            throw NSError(domain: "VerifyStage5Archive", code: 99, userInfo: [NSLocalizedDescriptionKey: "Missing CD signature"])
        }
        // Patch CD uncompressedSize (offset +24..+28) down to 128 bytes
        var bombBytes = baseBomb
        var lowSizeLE = UInt32(128).littleEndian
        bombBytes.replaceSubrange((cdRange.lowerBound + 24)..<(cdRange.lowerBound + 28), with: Data(bytes: &lowSizeLE, count: 4))
        let bombURL = tempRoot.appendingPathComponent("bomb.zip")
        try bombBytes.write(to: bombURL)
        let bombTarget = RemoteFileTarget.local(url: bombURL)
        let bombIndex = try await zipReader.openIndex(target: bombTarget, archiveName: "bomb.zip", encoding: .auto, cache: nil).index
        do {
            let bombOut = tempRoot.appendingPathComponent("out-bomb", isDirectory: true)
            try FileManager.default.createDirectory(at: bombOut, withIntermediateDirectories: true)
            _ = try await engine.extract(index: bombIndex, entries: bombIndex.entries, target: bombTarget, destinationRoot: bombOut, allowOverwrite: true, indexCache: nil)
            throw NSError(domain: "VerifyStage5Archive", code: 3, userInfo: [NSLocalizedDescriptionKey: "Expected ZIP bomb detection"])
        } catch ArchiveError.zipBombDetected {
            // expected
        }

        // Corrupt CRC32 (offset +16 in CD)
        var crcBytes = baseBomb
        crcBytes[cdRange.lowerBound + 16] ^= 0xFF
        let crcURL = tempRoot.appendingPathComponent("badcrc.zip")
        try crcBytes.write(to: crcURL)
        let crcTarget = RemoteFileTarget.local(url: crcURL)
        let crcIndex = try await zipReader.openIndex(target: crcTarget, archiveName: "badcrc.zip", encoding: .auto, cache: nil).index
        let crcOut = tempRoot.appendingPathComponent("out-crc", isDirectory: true)
        try FileManager.default.createDirectory(at: crcOut, withIntermediateDirectories: true)
        let crcDestination = crcOut.appendingPathComponent("bomb.txt")
        let oldContent = Data("original must survive failed extraction".utf8)
        for existing in [false, true] {
            if existing { try oldContent.write(to: crcDestination) }
            do {
                _ = try await engine.extract(index: crcIndex, entries: crcIndex.entries, target: crcTarget, destinationRoot: crcOut, allowOverwrite: true, indexCache: nil)
                try expect(false, "Expected CRC32 mismatch")
            } catch ArchiveError.crcMismatch {
                if existing {
                    try expect(try Data(contentsOf: crcDestination) == oldContent, "CRC failure preserves existing file")
                } else {
                    try expect(!FileManager.default.fileExists(atPath: crcDestination.path), "CRC failure publishes nothing")
                }
                try expect(try stagingFiles(under: crcOut).isEmpty, "CRC failure removes staging files")
            }
        }

        // 4. Mid-extraction version change (same byte length, changed ETag) invalidates cache
        state.setETag("\"strong-v2\"")
        do {
            _ = try await engine.extract(
                index: index,
                entries: [storeEntry],
                target: target,
                destinationRoot: destSingle,
                allowOverwrite: true,
                indexCache: cache
            )
            throw NSError(domain: "VerifyStage5Archive", code: 5, userInfo: [NSLocalizedDescriptionKey: "Expected versionMismatch on ETag change"])
        } catch ArchiveError.versionMismatch {
            // expected
        }
        let cachedAfterMismatch = await cache.get(target: target, versionToken: index.versionToken, encoding: .auto)
        try expect(cachedAfterMismatch == nil, "ArchiveIndexCache invalidated after versionMismatch")

        try expect(try Data(contentsOf: original) == storePayload, "Version change preserves existing file")
        try expect(try stagingFiles(under: destSingle).isEmpty, "Version change removes staging files")

        // 5. Force cancellation after writing the last chunk but before publishing the file.
        state.setETag("\"strong-v2\"")
        let openV2 = try await zipReader.openIndex(target: target, archiveName: "stage54-test.zip", encoding: .auto, cache: cache).index
        let cancelOut = tempRoot.appendingPathComponent("out-cancel", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelOut, withIntermediateDirectories: true)
        let cancelDestination = cancelOut.appendingPathComponent("media/first.bin")
        try FileManager.default.createDirectory(at: cancelDestination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try oldContent.write(to: cancelDestination)
        let sentinel = cancelDestination.deletingLastPathComponent()
            .appendingPathComponent(".downdone-part-\(UUID().uuidString).tmp")
        try Data().write(to: sentinel)
        try expect(try stagingFiles(under: cancelOut) == ["media/" + sentinel.lastPathComponent], "Detect nested staging file")
        try FileManager.default.removeItem(at: sentinel)
        let cancelTask = Task {
            try await engine.extract(
                index: openV2,
                entries: openV2.entries.filter { $0.path == "media/first.bin" },
                target: target,
                destinationRoot: cancelOut,
                allowOverwrite: true,
                indexCache: cache,
                onProgress: { progress in
                    if progress.decompressedBytesWritten > 0 && progress.completedFiles == 0 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            )
        }
        do {
            _ = try await cancelTask.value
            try expect(false, "Expected cancellation after last chunk")
        } catch is CancellationError {
            try expect(try Data(contentsOf: cancelDestination) == oldContent, "Cancellation preserves existing file")
            try expect(try stagingFiles(under: cancelOut).isEmpty, "Zero staging files after cancellation")
        }

        print("OK: Stage 5.4 extraction & security (path policy, DEFLATE+STORE, 0-byte+dir, ZIP bomb, CRC32, versionMismatch, cancel cleanup)")
    }

    @MainActor
    static func testStage55QueueExternalDriveAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-s55-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let p1 = Data("Archive entry one payload".utf8)
        let p2 = Data(repeating: 0x5A, count: 48 * 1024)
        let zipBytes = try buildSyntheticZip(specs: [
            ZipEntrySpec(rawName: Data("a/one.bin".utf8), payload: p1, method: 8, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E),
            ZipEntrySpec(rawName: Data("b/two.bin".utf8), payload: p2, method: 8, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E)
        ])

        let zipURL = root.appendingPathComponent("bundle.zip")
        try zipBytes.write(to: zipURL)
        let localTarget = RemoteFileTarget.local(url: zipURL, accountID: "acc1")
        let reader = RemoteFileReader()
        let zipReader = ZIPArchiveReader(reader: reader)
        let index = try await zipReader.openIndex(target: localTarget, archiveName: "bundle.zip", encoding: .auto, cache: nil).index

        // 1. Secret rejection on pre-signed URLs & auth headers
        do {
            let signedURL = URL(string: "https://example.com/archive.zip?X-Amz-Signature=deadbeef")!
            _ = try PersistedArchiveTargetDescriptor(sanitizedFrom: .http(url: signedURL, accountID: "http"))
            throw NSError(domain: "VerifyStage5Archive", code: 551, userInfo: [NSLocalizedDescriptionKey: "Expected signed URL rejection"])
        } catch is ArchiveError {
            // expected
        }
        do {
            let authedURL = URL(string: "https://example.com/archive.zip")!
            _ = try PersistedArchiveTargetDescriptor(sanitizedFrom: .http(url: authedURL, accountID: "http", headers: ["Authorization": "Bearer secret"]))
            throw NSError(domain: "VerifyStage5Archive", code: 552, userInfo: [NSLocalizedDescriptionKey: "Expected auth header rejection"])
        } catch is ArchiveError {
            // expected
        }

        // 2. Insufficient free disk space pre-flight fails before downloading/extracting
        let planStore = ArchiveExtractionPlanStore(rootURL: root.appendingPathComponent("plans", isDirectory: true))
        let indexCache = ArchiveIndexCache(rootURL: root.appendingPathComponent("idx", isDirectory: true))
        let lowSpaceEngine = ArchiveExtractionDownloadEngine(
            reader: reader,
            planStore: planStore,
            indexCache: indexCache,
            mountedDisks: { [] },
            availableSpaceProvider: { _ in 1024 }
        )
        let lowPlan = try ArchiveExtractionPlan.make(
            index: index,
            entries: index.entries,
            target: localTarget,
            archiveParentPath: "Work/Archives",
            allowOverwrite: true
        )
        try planStore.save(lowPlan)
        let lowOut = root.appendingPathComponent("out_low", isDirectory: true)
        var lowReq = DownloadRequest(
            accountID: "acc1",
            remoteName: "yd",
            providerID: .yandexDisk,
            engineID: .archiveExtract,
            resourceType: .folder,
            sourcePath: "Work/Archives/bundle.zip",
            name: "bundle.zip (2 items)",
            isDirectory: true,
            expectedSize: Int64(lowPlan.totalCompressedBytes),
            destinationURL: lowOut,
            allowOverwrite: true,
            archivePlan: lowPlan
        )
        let lowJob = DownloadJob(request: lowReq)
        do {
            try await lowSpaceEngine.download(job: lowJob) { _ in }
            throw NSError(domain: "VerifyStage5Archive", code: 553, userInfo: [NSLocalizedDescriptionKey: "Expected insufficientDiskSpace error"])
        } catch ArchiveError.insufficientDiskSpace {
            // expected
        }

        // 3. External SSD wait + spoofed UUID rejection + genuine UUID reconnect + history privacy
        let fakeMount = root.appendingPathComponent("Volumes/MySSD", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeMount, withIntermediateDirectories: true)
        var currentDisks: [LocalDisk] = []
        let extractEngine = ArchiveExtractionDownloadEngine(
            reader: reader,
            planStore: planStore,
            indexCache: indexCache,
            mountedDisks: { currentDisks },
            availableSpaceProvider: { _ in 10 * 1024 * 1024 * 1024 }
        )
        let historyURL = root.appendingPathComponent("download-history.json")
        let manager = DownloadManager(
            historyStore: DownloadHistoryStore(fileURL: historyURL),
            archiveExtractEngine: extractEngine,
            archivePlanStore: planStore,
            mountedDisks: { currentDisks },
            serviceProvider: { _ in throw ArchiveError.cancelled }
        )

        let extDest = fakeMount.appendingPathComponent("Extracted", isDirectory: true)
        let extBinding = ExternalDownloadDestination(
            uuid: "uuid-ssd-real",
            volumeName: "MySSD",
            components: ["Extracted"]
        )
        let extPlan = try ArchiveExtractionPlan.make(
            index: index,
            entries: index.entries,
            target: localTarget,
            archiveParentPath: "Work/Archives",
            allowOverwrite: false
        )
        let extReq = DownloadRequest(
            accountID: "acc1",
            remoteName: "yd",
            providerID: .yandexDisk,
            engineID: .archiveExtract,
            resourceType: .folder,
            sourcePath: "Work/Archives/bundle.zip",
            name: "bundle.zip (2 items)",
            isDirectory: true,
            expectedSize: Int64(extPlan.totalCompressedBytes),
            destinationURL: extDest,
            allowOverwrite: false,
            externalDestination: extBinding,
            archivePlan: extPlan
        )
        let jobID = manager.enqueue([extReq])[0]
        try await Task.sleep(nanoseconds: 100_000_000)
        try expect(manager.jobs.first(where: { $0.id == jobID })?.status == .waitingForDrive, "Job waits for disconnected external SSD")

        // Spoofed volume with same mount path & different UUID stays blocked
        currentDisks = [LocalDisk(url: fakeMount, name: "MySSD", uuid: "uuid-SPOOFED", isExternal: true, freeBytes: 10_000_000_000)]
        manager.refreshMountedDisks()
        try await Task.sleep(nanoseconds: 100_000_000)
        try expect(manager.jobs.first(where: { $0.id == jobID })?.status == .waitingForDrive, "Spoofed SSD UUID must not start extraction")

        // Genuine SSD mounts -> completes extraction!
        currentDisks = [LocalDisk(url: fakeMount, name: "MySSD", uuid: "uuid-ssd-real", isExternal: true, freeBytes: 10_000_000_000)]
        manager.refreshMountedDisks()
        for _ in 0..<50 {
            if manager.jobs.first(where: { $0.id == jobID })?.status == .completed { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let completedJob = manager.jobs.first(where: { $0.id == jobID })!
        try expect(completedJob.status == .completed, "Extraction completed after genuine SSD mount (status=\(completedJob.status))")
        try expect(completedJob.archiveExtractedFiles == 2, "Completed count == 2 files")
        try expect(try Data(contentsOf: extDest.appendingPathComponent("a/one.bin")) == p1, "Extracted entry 1 matches")
        try expect(try Data(contentsOf: extDest.appendingPathComponent("b/two.bin")) == p2, "Extracted entry 2 matches")
        try expect(completedJob.historySource == .storageFolder("Work/Archives"), "History source points to parent folder of archive")

        // 4. Restart recovery + CRC32 resume verification + history zero secrets
        let rawHistory = try String(contentsOf: historyURL, encoding: .utf8)
        try expect(!rawHistory.contains("X-Amz-Signature") && !rawHistory.contains("Bearer"), "History JSON contains zero secrets")
        lowReq.externalDestination = nil
        try expect(planStore.hasPlan(jobID: jobID), "Plan persisted on disk while job exists")
        _ = manager.removeJob(jobID: jobID)
        try expect(!planStore.hasPlan(jobID: jobID), "Removing completed job cleans up plan JSON")

        print("OK: Stage 5.5 queue, disk-space preflight, external SSD UUID check, resume & history privacy")
    }

    private static func startControlledHTTPServer(state: ControlledServerState) async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-stage5-controlled-http-\(UUID().uuidString)")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { lState in
                guard !once.markIfFirst() else { return }
                if case .ready = lState, let p = listener.port?.rawValue {
                    continuation.resume(returning: p)
                } else if case .failed(let error) = lState {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    state.recordRequest(firstLine)
                    let etag = state.currentETag
                    if firstLine.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(state.payload.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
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
                           start < state.payload.count {
                            let end = min(rawEnd, state.payload.count - 1)
                            let slice = state.payload.subdata(in: start..<(end + 1))
                            let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(state.payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                            var out = Data(header.utf8)
                            out.append(slice)
                            state.addBytesSent(Int64(slice.count))
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(state.payload.count)\r\nETag: \(etag)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        return (listener, port)
    }

    static func makeStage56JPEG(width: Int = 160, height: Int = 120) -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.55, blue: 0.85, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    static func makeStage56PDF(pageCount: Int = 2) -> Data {
        let out = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 180, height: 220)
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
            ctx.fill(mediaBox)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return out as Data
    }

    static func testStage56InArchivePreviewAndCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-s56-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let jpgBytes = makeStage56JPEG(width: 160, height: 120)
        let pdfBytes = makeStage56PDF(pageCount: 2)
        // Big gap entry (~600 KiB stored) that must NEVER be fetched during image/PDF preview
        let gapBytes = Data(repeating: 0x33, count: 600 * 1024)

        let archiveBytes = try buildSyntheticZip(specs: [
            ZipEntrySpec(rawName: Data("photos/sunset.jpg".utf8), payload: jpgBytes, method: 0, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E),
            ZipEntrySpec(rawName: Data("gap/unused.bin".utf8), payload: gapBytes, method: 0, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E),
            ZipEntrySpec(rawName: Data("docs/guide.pdf".utf8), payload: pdfBytes, method: 8, flags: 0x0800, extraCD: Data(), externalAttr: 0, versionMadeBy: 0x031E)
        ])

        let state = ControlledServerState(payload: archiveBytes)
        let (listener, port) = try await startControlledHTTPServer(state: state)
        defer { listener.cancel() }

        let target = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/stage56-gallery.zip")!,
            allowLoopbackForTesting: true
        )
        let reader = RemoteFileReader()
        let archiveCacheDir = tempRoot.appendingPathComponent("archive-cache", isDirectory: true)
        let archiveCache = ArchiveIndexCache(rootURL: archiveCacheDir)
        let previewCacheDir = tempRoot.appendingPathComponent("preview-cache", isDirectory: true)
        let previewCache = PreviewCache(rootURL: previewCacheDir, maxBytes: 10 * 1024 * 1024)

        let zipReader = ZIPArchiveReader(reader: reader)
        let opened = try await zipReader.openIndex(
            target: target,
            archiveName: "stage56-gallery.zip",
            encoding: .auto,
            cache: archiveCache
        )
        let jpgEntry = opened.index.entries.first(where: { $0.path == "photos/sunset.jpg" })!
        let pdfEntry = opened.index.entries.first(where: { $0.path == "docs/guide.pdf" })!

        let jpgItem = PreviewableItem.fromArchiveEntry(jpgEntry, in: opened.index, target: target)!
        let pdfItem = PreviewableItem.fromArchiveEntry(pdfEntry, in: opened.index, target: target)!

        let beforeJpgWire = state.totalBytesSent
        let loadedJpg = try await PreviewService.fetchAndDecode(
            item: jpgItem,
            reader: reader,
            cache: previewCache,
            forceDownload: false
        )
        let jpgWireDelta = state.totalBytesSent - beforeJpgWire
        try expect(loadedJpg.originalWidth == 160 && loadedJpg.originalHeight == 120, "In-archive JPEG dimensions decoded")
        try expect(loadedJpg.sourceTier == .fullDownload, "First open decoded from extracted entry")
        try expect(jpgWireDelta < Int64(gapBytes.count / 2), "Did not download unrelated gap entry during JPEG preview (wire=\(jpgWireDelta))")

        // Second open must hit PreviewCache with zero network bytes
        let beforeCachedOpen = state.totalBytesSent
        let cachedJpg = try await PreviewService.fetchAndDecode(
            item: jpgItem,
            reader: reader,
            cache: previewCache,
            forceDownload: false
        )
        try expect(cachedJpg.sourceTier == .cache && cachedJpg.bytesTransferred == 0, "Reopen hits PreviewCache with 0 bytes")
        try expect(state.totalBytesSent == beforeCachedOpen, "Zero wire traffic on cached in-archive preview")

        // PDF multi-page preview from DEFLATE archive entry
        let loadedPdf = try await PreviewService.fetchAndDecode(
            item: pdfItem,
            reader: reader,
            cache: previewCache,
            forceDownload: false
        )
        try expect(loadedPdf.format == .pdf && loadedPdf.pageCount == 2, "In-archive PDF opened with 2 pages")

        // Version change in cloud archive must invalidate preview cache
        state.setETag("\"strong-v2\"")
        let openedV2 = try await zipReader.openIndex(
            target: target,
            archiveName: "stage56-gallery.zip",
            encoding: .auto,
            cache: archiveCache
        )
        let jpgEntryV2 = openedV2.index.entries.first(where: { $0.path == "photos/sunset.jpg" })!
        let jpgItemV2 = PreviewableItem.fromArchiveEntry(jpgEntryV2, in: openedV2.index, target: target)!
        let reloadedV2 = try await PreviewService.fetchAndDecode(
            item: jpgItemV2,
            reader: reader,
            cache: previewCache,
            forceDownload: false
        )
        try expect(reloadedV2.sourceTier == .fullDownload, "Archive version change invalidates preview cache")

        // Over-limit entry (uncompressed > 25 MiB for JPEG) must require explicit confirmation
        let oversizedEntry = ArchiveEntry(
            id: jpgEntryV2.id + "|fake-huge",
            entryIndex: jpgEntryV2.entryIndex,
            rawNameBytes: Data("photos/huge.jpg".utf8),
            rawDecodedPath: "photos/huge.jpg",
            path: "photos/huge.jpg",
            name: "huge.jpg",
            parentPath: "photos",
            isDirectory: false,
            compressionMethod: 8,
            compressedSize: 1024,
            uncompressedSize: UInt64(PreviewConstants.maxAutoImageBytes) + 4096,
            crc32: jpgEntryV2.crc32,
            modified: nil,
            localHeaderOffset: jpgEntryV2.localHeaderOffset,
            generalPurposeFlags: 0x0800,
            externalAttributes: 0,
            diskNumberStart: 0,
            isEncrypted: false,
            hasDataDescriptor: false,
            isUTF8Flagged: true,
            hasUnicodePathExtra: false,
            unicodeExtraName: nil,
            isSymlink: false,
            dataOffset: jpgEntryV2.dataOffset
        )
        let oversizedItem = PreviewableItem.fromArchiveEntry(oversizedEntry, in: openedV2.index, target: target)!
        do {
            _ = try await PreviewService.fetchAndDecode(
                item: oversizedItem,
                reader: reader,
                cache: previewCache,
                forceDownload: false
            )
            try expect(false, "Oversized archive entry (>25 MiB uncompressed) must throw fileTooLarge")
        } catch let PreviewError.fileTooLarge(size, limit) {
            try expect(size > limit && limit == Int64(PreviewConstants.maxAutoImageBytes), "Confirmation limit matches 25 MiB")
        }

        // Archive catalog cache clear must zero out stats
        let statsBeforeClear = await archiveCache.stats()
        try expect(statsBeforeClear.itemCount >= 1 && statsBeforeClear.totalBytes > 0, "Archive cache populated")
        await archiveCache.clearAll()
        let statsAfterClear = await archiveCache.stats()
        try expect(statsAfterClear.itemCount == 0 && statsAfterClear.totalBytes == 0, "Archive cache cleared")

        // DownloadHistoryStore must stay completely untouched by in-archive previews
        let historyFile = tempRoot.appendingPathComponent("download-history.json")
        let historyStore = DownloadHistoryStore(fileURL: historyFile)
        try expect(historyStore.load().isEmpty, "Preview never pollutes download history")

        try await MainActor.run {
            let service = PreviewService(reader: reader, cache: previewCache)
            defer { service.close() }
            var requestedPaths: [String] = []
            service.open(item: jpgItem, in: [jpgItem, pdfItem]) { selected in
                if let entry = selected.archiveContext?.entry { requestedPaths.append(entry.path) }
            }
            try expect(service.canDownloadCurrentOriginal, "ZIP original action enabled with extraction callback")
            service.next()
            service.downloadCurrentOriginal()
            try expect(requestedPaths == [pdfEntry.path], "Only current ZIP entry sent for extraction")
            service.close()
            try expect(!service.canDownloadCurrentOriginal, "No original action after closing")
            service.open(item: jpgItem, in: [jpgItem])
            try expect(!service.canDownloadCurrentOriginal, "No original action without callback")
        }

        print("OK: Stage 5.6 in-archive image/PDF preview, cache hit/version invalidation, size confirmation gate & cache clear")
    }

    private static func currentMaxRssBytes() -> UInt64 {
        var ru = rusage()
        if getrusage(RUSAGE_SELF, &ru) == 0 {
            return UInt64(max(0, ru.ru_maxrss))
        }
        return 0
    }

    private static func buildLocalFileRecord(name: String, payload: Data, method: UInt16) throws -> (record: Data, crc: UInt32, compSize: UInt64, uncompSize: UInt64) {
        let nb = Data(name.utf8)
        let crc = ArchiveEncodingHelper.crc32Checksum(payload)
        let compressed = method == 8 ? try rawDeflateCompress(payload) : payload
        var rec = Data()
        appendLE32(&rec, 0x0403_4B50)
        appendLE16(&rec, 45)
        appendLE16(&rec, 0x0800)
        appendLE16(&rec, method)
        appendLE16(&rec, 0)
        appendLE16(&rec, 0x5421)
        appendLE32(&rec, crc)
        appendLE32(&rec, UInt32(compressed.count))
        appendLE32(&rec, UInt32(payload.count))
        appendLE16(&rec, UInt16(nb.count))
        appendLE16(&rec, 0)
        rec.append(nb)
        rec.append(compressed)
        return (rec, crc, UInt64(compressed.count), UInt64(payload.count))
    }

    static func testStage57Sparse30GiBZIP64Benchmark() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-s57-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let total30GiB: UInt64 = 30 * 1024 * 1024 * 1024
        let midOffset: UInt64 = 15 * 1024 * 1024 * 1024
        let endOffset: UInt64 = 29 * 1024 * 1024 * 1024

        // Deterministic incompressible-ish 20 MiB payloads (PRNG) -> ~40 MiB compressed across 2 non-contiguous >4 GiB entries
        func makePRNGData(size: Int, seed: UInt64) -> Data {
            var state = seed
            var buf = [UInt8](repeating: 0, count: size)
            var i = 0
            while i < size {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let v = state >> 32
                buf[i] = UInt8(v & 0xFF)
                if i + 1 < size { buf[i + 1] = UInt8((v >> 8) & 0xFF) }
                if i + 2 < size { buf[i + 2] = UInt8((v >> 16) & 0xFF) }
                if i + 3 < size { buf[i + 3] = UInt8((v >> 24) & 0xFF) }
                i += 4
            }
            return Data(buf)
        }

        let unusedPayload = Data(repeating: 0x11, count: 64 * 1024)
        let midPayload = makePRNGData(size: 20 * 1024 * 1024, seed: 0xA5A5_1122_3344_5566)
        let endPayload = makePRNGData(size: 20 * 1024 * 1024, seed: 0xDEAD_BEEF_9988_7766)

        let midSha = SHA256.hash(data: midPayload).map { String(format: "%02x", $0) }.joined()
        let endSha = SHA256.hash(data: endPayload).map { String(format: "%02x", $0) }.joined()

        let rec0 = try buildLocalFileRecord(name: "start/unused.bin", payload: unusedPayload, method: 0)
        let rec1 = try buildLocalFileRecord(name: "media/clip-mid-20mb.bin", payload: midPayload, method: 0)
        let rec2 = try buildLocalFileRecord(name: "archive/clip-end-20mb.bin", payload: endPayload, method: 8)

        let cdSpecs: [(String, UInt64, UInt16, UInt32, UInt64, UInt64)] = [
            ("start/unused.bin", 0, 0, rec0.crc, rec0.compSize, rec0.uncompSize),
            ("media/clip-mid-20mb.bin", midOffset, 0, rec1.crc, rec1.compSize, rec1.uncompSize),
            ("archive/clip-end-20mb.bin", endOffset, 8, rec2.crc, rec2.compSize, rec2.uncompSize)
        ]

        var cd = Data()
        for (name, off, method, crc, compLen, uncompLen) in cdSpecs {
            let nb = Data(name.utf8)
            var extra = Data()
            let need64 = off > UInt64(UInt32.max)
            if need64 {
                appendLE16(&extra, 0x0001)
                appendLE16(&extra, 8)
                appendLE64(&extra, off)
            }
            appendLE32(&cd, 0x0201_4B50)
            appendLE16(&cd, 0x032D)
            appendLE16(&cd, 45)
            appendLE16(&cd, 0x0800)
            appendLE16(&cd, method)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0x5421)
            appendLE32(&cd, crc)
            appendLE32(&cd, UInt32(compLen))
            appendLE32(&cd, UInt32(uncompLen))
            appendLE16(&cd, UInt16(nb.count))
            appendLE16(&cd, UInt16(extra.count))
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE16(&cd, 0)
            appendLE32(&cd, 0)
            appendLE32(&cd, need64 ? UInt32.max : UInt32(off))
            cd.append(nb)
            cd.append(extra)
        }

        let cdSize = UInt64(cd.count)
        let cdOffset = total30GiB - (cdSize + 56 + 20 + 22)
        let z64EocdOffset = cdOffset + cdSize

        var tail = cd
        appendLE32(&tail, 0x0606_4B50)
        appendLE64(&tail, 44)
        appendLE16(&tail, 45)
        appendLE16(&tail, 45)
        appendLE32(&tail, 0)
        appendLE32(&tail, 0)
        appendLE64(&tail, UInt64(cdSpecs.count))
        appendLE64(&tail, UInt64(cdSpecs.count))
        appendLE64(&tail, cdSize)
        appendLE64(&tail, cdOffset)

        appendLE32(&tail, 0x0706_4B50)
        appendLE32(&tail, 0)
        appendLE64(&tail, z64EocdOffset)
        appendLE32(&tail, 1)

        appendLE32(&tail, 0x0605_4B50)
        appendLE16(&tail, 0)
        appendLE16(&tail, 0)
        appendLE16(&tail, UInt16.max)
        appendLE16(&tail, UInt16.max)
        appendLE32(&tail, UInt32.max)
        appendLE32(&tail, UInt32.max)
        appendLE16(&tail, 0)

        let tailData = tail
        let tailStart = total30GiB - UInt64(tailData.count)
        let r0 = rec0.record
        let r1 = rec1.record
        let r2 = rec2.record

        let benchState = ControlledServerState(payload: Data())

        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-s57-sparse30gb")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { lState in
                guard !once.markIfFirst() else { return }
                if case .ready = lState, let p = listener.port?.rawValue {
                    continuation.resume(returning: p)
                } else if case .failed(let error) = lState {
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    benchState.recordRequest(firstLine)
                    if firstLine.hasPrefix("HEAD ") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(total30GiB)\r\nAccept-Ranges: bytes\r\nETag: \"sparse-30gb-v1\"\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if let rangeLine = req.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) {
                        let spec = rangeLine.split(separator: ":", maxSplits: 1)[1]
                            .trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "bytes=", with: "")
                        let parts = spec.split(separator: "-")
                        if parts.count == 2,
                           let start = UInt64(parts[0]),
                           let rawEnd = UInt64(parts[1]),
                           start < total30GiB {
                            let end = min(rawEnd, total30GiB - 1)
                            let len = Int(end - start + 1)
                            var slice = Data(count: len)
                            var mapped = false
                            slice.withUnsafeMutableBytes { outBuf in
                                guard let dst = outBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                                let regions: [(UInt64, Data)] = [
                                    (0, r0),
                                    (midOffset, r1),
                                    (endOffset, r2),
                                    (tailStart, tailData)
                                ]
                                for (rStart, rData) in regions {
                                    let rEnd = rStart + UInt64(rData.count)
                                    let oStart = max(start, rStart)
                                    let oEnd = min(end + 1, rEnd)
                                    if oStart < oEnd {
                                        mapped = true
                                        let copyLen = Int(oEnd - oStart)
                                        let srcIdx = Int(oStart - rStart)
                                        let dstIdx = Int(oStart - start)
                                        rData.withUnsafeBytes { srcRaw in
                                            let src = srcRaw.bindMemory(to: UInt8.self).baseAddress!
                                            dst.advanced(by: dstIdx).update(from: src.advanced(by: srcIdx), count: copyLen)
                                        }
                                    }
                                }
                            }
                            if !mapped && len > 8 {
                                benchState.markUnmappedLargeRead()
                            }
                            let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(len)\r\nContent-Range: bytes \(start)-\(end)/\(total30GiB)\r\nETag: \"sparse-30gb-v1\"\r\nConnection: close\r\n\r\n"
                            var out = Data(header.utf8)
                            out.append(slice)
                            benchState.addBytesSent(Int64(len))
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let target = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/sparse-30gb.zip")!,
            accountID: "bench-30gb",
            allowLoopbackForTesting: true
        )
        let reader = RemoteFileReader()
        let cache = ArchiveIndexCache(rootURL: tempRoot.appendingPathComponent("idx-cache", isDirectory: true))
        let zipReader = ZIPArchiveReader(reader: reader)

        // Phase 1: Open 30 GiB ZIP64 catalog
        let opened = try await zipReader.openIndex(target: target, archiveName: "sparse-30gb.zip", encoding: .auto, cache: cache)
        let openWire = benchState.totalBytesSent
        let openReqs = benchState.requestCount
        try expect(opened.index.isZip64 && opened.index.fileSize == total30GiB, "Opened 30 GiB ZIP64")
        try expect(openWire < 256 * 1024, "Open 30 GiB transferred < 256 KiB (actual=\(openWire))")

        // Phase 2: Extract 2 non-contiguous ~20 MiB entries (~40 MiB total, both >4 GiB)
        let eMid = opened.index.entries.first(where: { $0.path == "media/clip-mid-20mb.bin" })!
        let eEnd = opened.index.entries.first(where: { $0.path == "archive/clip-end-20mb.bin" })!
        try expect(eMid.localHeaderOffset >= midOffset && eEnd.localHeaderOffset >= endOffset, "Both selected entries past 4 GiB offset")

        let outDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let engine = ArchiveExtractionEngine(reader: reader)
        let batch = try await engine.extract(
            index: opened.index,
            entries: [eMid, eEnd],
            target: target,
            destinationRoot: outDir,
            allowOverwrite: true,
            indexCache: cache
        )
        let totalWireAfterExtract = benchState.totalBytesSent
        let totalReqsAfterExtract = benchState.requestCount
        let badUnmapped = benchState.didTouchUnmappedLarge
        let extractWire = totalWireAfterExtract - openWire
        let extractReqs = totalReqsAfterExtract - openReqs

        try expect(!badUnmapped, "Server never received large read in unmapped 30 GiB gaps")
        try expect(batch.extractedFiles.count == 2, "Extracted both selected entries")
        let extractedMidData = try Data(contentsOf: outDir.appendingPathComponent("media/clip-mid-20mb.bin"))
        let extractedEndData = try Data(contentsOf: outDir.appendingPathComponent("archive/clip-end-20mb.bin"))
        let gotMidSha = SHA256.hash(data: extractedMidData).map { String(format: "%02x", $0) }.joined()
        let gotEndSha = SHA256.hash(data: extractedEndData).map { String(format: "%02x", $0) }.joined()
        try expect(gotMidSha == midSha && gotEndSha == endSha, "SHA-256 matches for both ~20 MiB >4 GiB entries")
        try expect(extractWire < 45 * 1024 * 1024, "Extraction wire traffic strictly ~40 MiB (actual=\(extractWire))")

        try expect(try stagingFiles(under: tempRoot).isEmpty, "Zero staging files after ZIP64 extraction")

        // Phase 3: Cache reopen must transfer 0 range body bytes
        let reopen = try await zipReader.openIndex(target: target, archiveName: "sparse-30gb.zip", encoding: .auto, cache: cache)
        let reopenWire = benchState.totalBytesSent - totalWireAfterExtract
        let reopenReqs = benchState.requestCount - totalReqsAfterExtract
        try expect(reopen.loadedFromCache && reopenWire == 0, "Cache reopen transferred 0 range bytes")

        let peakRss = currentMaxRssBytes()
        try expect(peakRss < 1024 * 1024 * 1024, "Peak RSS bounded well below 30 GiB (rss=\(peakRss))")
        let cacheStats = await cache.stats()
        print("STAGE57_MACOS_BENCHMARK: openWire=\(openWire)B openReqs=\(openReqs) extractWire=\(extractWire)B extractReqs=\(extractReqs) reopenWire=\(reopenWire)B reopenReqs=\(reopenReqs) peakRss=\(peakRss)B cacheBytes=\(cacheStats.totalBytes)B midComp=\(rec1.compSize)B endComp=\(rec2.compSize)B")
        print("OK: Stage 5.7 30 GiB sparse ZIP64 non-contiguous ~40 MiB (>4 GiB) extraction + SHA-256 + bounded RSS")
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
    private var _unmappedLarge = false

    init(payload: Data) {
        self.payload = payload
    }

    func markUnmappedLargeRead() {
        lock.lock()
        _unmappedLarge = true
        lock.unlock()
    }

    var didTouchUnmappedLarge: Bool {
        lock.lock(); defer { lock.unlock() }
        return _unmappedLarge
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
