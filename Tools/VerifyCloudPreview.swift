import Foundation
import Network

@main
struct VerifyCloudPreview {
    static func main() async {
        do {
            try testPreviewFormatsAndMagicBytes()
            try await testPreviewCacheLRUAndAccountIsolation()
            try await testRemoteFileReaderLocalRangeAndCap()
            try await testRemoteFileReaderHTTPRangeAndIgnored200Abort()
            print("VSE PROVERKI CLOUD PREVIEW 4.1 PROYDENY")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw NSError(domain: "VerifyCloudPreview", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    static func testPreviewFormatsAndMagicBytes() throws {
        try expect(PreviewFormat.from(fileName: "photo.JPG") == .jpeg, "JPG extension")
        try expect(PreviewFormat.from(fileName: "doc.pdf") == .pdf, "PDF extension")
        try expect(PreviewFormat.from(fileName: "shot.cr3") == .raw, "CR3 extension")
        try expect(PreviewFormat.from(fileName: "clip.mp4") == nil, "MP4 unsupported")

        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        try expect(PreviewFormat.sniff(data: jpegBytes) == .jpeg, "Sniff JPEG")
        try expect(PreviewFormat.isActualFormatSafe(data: jpegBytes, expectedKind: .image), "JPEG safe image")
        try expect(!PreviewFormat.isActualFormatSafe(data: Data("<html><body>404</body></html>".utf8), expectedKind: .image), "Reject disguised HTML")
        try expect(PreviewFormat.isActualFormatSafe(data: Data("%PDF-1.7\n...".utf8), expectedKind: .pdf), "PDF safe")
        print("OK: preview formats & magic bytes")
    }

    static func testPreviewCacheLRUAndAccountIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-preview-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = PreviewCache(rootURL: dir, maxBytes: 1200)
        await cache.put(
            data: Data(repeating: 0xAA, count: 500),
            providerID: "yandex-disk",
            accountID: "acc-1",
            path: "Photos/img1.jpg",
            versionID: "v1",
            variant: .screen,
            width: 800,
            height: 600,
            mimeType: "image/jpeg",
            sourceTier: .partialRead,
            originalSize: 5000,
            bytesTransferred: 500
        )
        try await Task.sleep(for: .milliseconds(20))
        await cache.put(
            data: Data(repeating: 0xBB, count: 500),
            providerID: "yandex-disk",
            accountID: "acc-2",
            path: "Photos/img1.jpg",
            versionID: "v1",
            variant: .screen,
            width: 800,
            height: 600,
            mimeType: "image/jpeg",
            sourceTier: .partialRead,
            originalSize: 5000,
            bytesTransferred: 500
        )

        // Touch acc-1 so acc-2 is LRU
        let hit1 = await cache.get(providerID: "yandex-disk", accountID: "acc-1", path: "Photos/img1.jpg", versionID: "v1", variant: .screen)
        try expect(hit1 != nil && hit1?.width == 800, "Cache hit for acc-1")

        // Version mismatch must miss
        let missV2 = await cache.get(providerID: "yandex-disk", accountID: "acc-1", path: "Photos/img1.jpg", versionID: "v2", variant: .screen)
        try expect(missV2 == nil, "Cache miss on version change")

        try await Task.sleep(for: .milliseconds(20))
        // Insert 600 bytes -> total 1600 > 1200 -> evicts acc-2
        await cache.put(
            data: Data(repeating: 0xCC, count: 600),
            providerID: "yandex-disk",
            accountID: "acc-1",
            path: "Photos/img2.jpg",
            versionID: "v1",
            variant: .screen,
            mimeType: "image/jpeg",
            sourceTier: .partialRead
        )

        let stats = await cache.stats()
        try expect(stats.totalBytes <= 1200, "LRU cap respected")
        let evicted = await cache.get(providerID: "yandex-disk", accountID: "acc-2", path: "Photos/img1.jpg", versionID: "v1", variant: .screen)
        try expect(evicted == nil, "Oldest entry evicted")

        let freed = await cache.clearAccount(accountID: "acc-1")
        try expect(freed == 1100, "clearAccount freed acc-1 bytes")
        let afterClear = await cache.stats()
        try expect(afterClear.totalBytes == 0, "Cache empty after clearAccount")
        print("OK: PreviewCache LRU & account isolation")
    }

    static func testRemoteFileReaderLocalRangeAndCap() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-reader-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("sample.bin")
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        try payload.write(to: fileURL)

        let reader = RemoteFileReader()
        let target = RemoteFileTarget.local(url: fileURL)
        let meta = try await reader.stat(target)
        try expect(meta.size == 4096, "Local stat size")

        let slice = try await reader.readRange(target, offset: 100, length: 64, maxBytes: 1024)
        try expect(slice.bytesTransferred == 64, "Local range byte count")
        try expect(slice.data == payload.subdata(in: 100..<164), "Local range exact payload")

        do {
            _ = try await reader.readFull(target, maxBytes: 2000)
            try expect(false, "readFull should fail above cap")
        } catch PreviewError.fileTooLarge {
            // expected
        }
        print("OK: RemoteFileReader local range & cap")
    }

    static func testRemoteFileReaderHTTPRangeAndIgnored200Abort() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-http-range")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class ResumeOnce: @unchecked Sendable {
                var resumed = false
            }
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                guard !once.resumed else { return }
                if case .ready = state, let port = listener.port?.rawValue {
                    once.resumed = true
                    continuation.resume(returning: port)
                } else if case .failed(let error) = state {
                    once.resumed = true
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let response: Data
                    if req.hasPrefix("HEAD ") {
                        response = Data("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nAccept-Ranges: bytes\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n".utf8)
                    } else if req.contains("/range") {
                        let body = "0123456789"
                        response = Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 10\r\nContent-Range: bytes 5-14/1000\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n\(body)".utf8)
                        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    } else {
                        let chunk = String(repeating: "A", count: 2048)
                        response = Data("HTTP/1.1 200 OK\r\nContent-Length: 9000000\r\nConnection: close\r\n\r\n\(chunk)".utf8)
                        conn.send(content: response, completion: .contentProcessed { _ in
                            queue.asyncAfter(deadline: .now() + 2) {
                                conn.cancel()
                            }
                        })
                        return
                    }
                    conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }
        try expect(port > 0, "HTTP test server port")

        let reader = RemoteFileReader()
        let rangeTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/range")!,
            allowLoopbackForTesting: true
        )
        let statMeta = try await reader.stat(rangeTarget)
        try expect(statMeta.size == 1000 && statMeta.supportsRange, "HTTP HEAD stat")

        let res = try await reader.readRange(rangeTarget, offset: 5, length: 10, maxBytes: 1024)
        try expect(res.bytesTransferred == 10 && String(decoding: res.data, as: UTF8.self) == "0123456789", "HTTP 206 read")

        let ignoreTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/ignore")!,
            allowLoopbackForTesting: true
        )
        do {
            _ = try await reader.readRange(ignoreTarget, offset: 5, length: 10, maxBytes: 1024)
            try expect(false, "Should abort when server returns 200 for range")
        } catch PreviewError.rangeIgnoredFullResponse {
            // expected
        }
        print("OK: RemoteFileReader HTTP range & 200 abort")
    }
}

private final class PortBox: @unchecked Sendable {
    var port: UInt16 = 0
}
