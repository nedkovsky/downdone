import CoreGraphics
import Foundation
import ImageIO
import Network
import PDFKit
import UniformTypeIdentifiers

@main
struct VerifyCloudPreview {
    static func main() async {
        do {
            try testPreviewFormatsAndMagicBytes()
            try await testPreviewCacheLRUAndAccountIsolation()
            try await testRemoteFileReaderLocalRangeAndCap()
            try await testRemoteFileReaderHTTPRangeAndIgnored200Abort()
            try await testImageDecoderExifAndLimits()
            try await testPDFPreviewProviderMultiPageAndSecurity()
            try await testRawEmbeddedThumbnailGifAndTiff()
            try await testPreviewServiceLargeFileGateAndRapidSwitch()
            try await testAcceptanceScenarios50PhotosVersionChangeCancelOfflineAndHistoryIsolation()
            print("VSE PROVERKI CLOUD PREVIEW 4.4 PROYDENY")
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

    static func makeSolidJPEG(width: Int, height: Int, orientation: Int = 1) -> Data {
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
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    static func testImageDecoderExifAndLimits() async throws {
        // Orientation 6 swaps reported width & height and caps longest side to 2560
        let jpeg = makeSolidJPEG(width: 3000, height: 1200, orientation: 6)
        let decoded = try await ImagePreviewDecoder.decode(data: jpeg, expectedKind: .image, maxDimension: 2560)
        try expect(decoded.originalWidth == 1200 && decoded.originalHeight == 3000, "EXIF orientation 6 swaps W/H")
        try expect(decoded.displayHeight <= 2560 && decoded.displayWidth <= 2560, "Caps preview to 2560px")

        do {
            _ = try await ImagePreviewDecoder.decode(data: Data("not an image".utf8), expectedKind: .image)
            try expect(false, "Corrupted image must fail")
        } catch PreviewError.corruptedFile {
            // expected
        }
        print("OK: ImagePreviewDecoder EXIF, 2560px cap & corrupted rejection")
    }

    static func makeMultiPagePDF(pageCount: Int) -> Data {
        let out = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1)
            ctx.fill(mediaBox)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return out as Data
    }

    static func testPDFPreviewProviderMultiPageAndSecurity() async throws {
        let pdfData = makeMultiPagePDF(pageCount: 3)
        let inspected = try await PDFPreviewProvider.inspect(data: pdfData)
        try expect(inspected.pageCount == 3, "Multi-page PDF has 3 pages")

        do {
            _ = try await PDFPreviewProvider.inspect(data: Data("%PDF-1.4\ncorrupted-body".utf8))
            try expect(false, "Corrupted PDF must fail")
        } catch PreviewError.corruptedFile {
            // expected
        }
        print("OK: PDFPreviewProvider multi-page & corrupted rejection")
    }

    static func testRawEmbeddedThumbnailGifAndTiff() async throws {
        // GIF first frame
        let gifOut = NSMutableData()
        let gifDest = CGImageDestinationCreateWithData(gifOut, UTType.gif.identifier as CFString, 1, nil)!
        let cs = CGColorSpaceCreateDeviceRGB()
        let cg = CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 320, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        CGImageDestinationAddImage(gifDest, cg, nil)
        CGImageDestinationFinalize(gifDest)
        let decodedGif = try await ImagePreviewDecoder.decode(data: gifOut as Data, expectedKind: .image)
        try expect(decodedGif.originalWidth == 80 && decodedGif.originalHeight == 80, "GIF decoded")

        // TIFF
        let tiffOut = NSMutableData()
        let tiffDest = CGImageDestinationCreateWithData(tiffOut, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(tiffDest, cg, nil)
        CGImageDestinationFinalize(tiffDest)
        let decodedTiff = try await ImagePreviewDecoder.decode(data: tiffOut as Data, expectedKind: .image)
        try expect(decodedTiff.originalWidth == 80 && decodedTiff.originalHeight == 80, "TIFF decoded")

        // Synthetic RAW header containing embedded 240x180 JPEG
        let embedded = makeSolidJPEG(width: 240, height: 180)
        var rawBlob = Data([0x49, 0x49, 0x2A, 0x00, 0x10, 0x00, 0x00, 0x00, 0x43, 0x52])
        rawBlob.append(Data(repeating: 0, count: 128))
        rawBlob.append(embedded)
        let extracted = EmbeddedThumbnailExtractor.extractJPEG(from: rawBlob)
        try expect(extracted != nil, "Embedded RAW JPEG thumbnail extracted (size=\(embedded.count))")
        if let extracted {
            let decodedRawThumb = try await ImagePreviewDecoder.decode(data: extracted, expectedKind: .image)
            try expect(decodedRawThumb.originalWidth == 240 && decodedRawThumb.originalHeight == 180, "RAW thumb decoded")
        }
        print("OK: RAW embedded thumbnail, GIF first frame & TIFF")
    }

    @MainActor
    static func testPreviewServiceLargeFileGateAndRapidSwitch() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "verify-2gb-gate")
        let headCount = CounterBox()
        let fullGetCountBox = CounterBox()
        let jpeg = makeSolidJPEG(width: 120, height: 80)

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                if case .ready = state, let port = listener.port?.rawValue {
                    once.done = true
                    continuation.resume(returning: port)
                } else if case .failed(let error) = state {
                    once.done = true
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let req = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    if req.hasPrefix("HEAD ") {
                        headCount.increment()
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2147483648\r\nAccept-Ranges: none\r\nETag: \"huge-v1\"\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    } else if req.contains("/huge") {
                        fullGetCountBox.increment()
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2147483648\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    } else {
                        let header = "HTTP/1.1 200 OK\r\nContent-Length: \(jpeg.count)\r\nETag: \"small-v1\"\r\nConnection: close\r\n\r\n"
                        var payload = Data(header.utf8)
                        payload.append(jpeg)
                        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                    }
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-service-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PreviewCache(rootURL: dir)
        let service = PreviewService(reader: RemoteFileReader(), cache: cache)

        let hugeTarget = RemoteFileTarget.http(
            url: URL(string: "http://127.0.0.1:\(port)/huge.jpg")!,
            allowLoopbackForTesting: true
        )
        let hugeItem = PreviewableItem(
            id: "huge",
            name: "huge.jpg",
            path: "huge.jpg",
            size: 2_147_483_648,
            modified: nil,
            mimeType: "image/jpeg",
            format: .jpeg,
            target: hugeTarget,
            storageItem: nil,
            localURL: nil
        )
        service.open(item: hugeItem, in: [hugeItem])
        try await Task.sleep(for: .milliseconds(300))
        if case .needsConfirmation(_, let size, _, _) = service.state {
            try expect(size == 2_147_483_648, "2 GB confirmation gate reports 2 GB")
        } else {
            try expect(false, "Expected needsConfirmation for 2 GB file, got \(service.state)")
        }
        try expect(fullGetCountBox.value == 0, "2 GB file was never auto-downloaded")

        // Test rapid switch across 5 items without stale frame leak
        let dirLocal = dir.appendingPathComponent("local", isDirectory: true)
        try FileManager.default.createDirectory(at: dirLocal, withIntermediateDirectories: true)
        var list: [PreviewableItem] = []
        for i in 1...5 {
            let fileURL = dirLocal.appendingPathComponent("photo-\(i).jpg")
            try makeSolidJPEG(width: 100 + i * 10, height: 80).write(to: fileURL)
            list.append(PreviewableItem(
                id: "item-\(i)",
                name: "photo-\(i).jpg",
                path: fileURL.path,
                size: nil,
                modified: nil,
                mimeType: "image/jpeg",
                format: .jpeg,
                target: .local(url: fileURL),
                storageItem: nil,
                localURL: fileURL
            ))
        }
        service.open(item: list[0], in: list)
        service.selectIndex(1)
        service.selectIndex(2)
        service.selectIndex(4)
        try await Task.sleep(for: .milliseconds(400))
        if case .loaded(let doc) = service.state {
            try expect(doc.item.id == "item-5" && doc.originalWidth == 150, "Only latest item-5 loaded cleanly")
        } else {
            try expect(false, "Expected item-5 loaded, got \(service.state)")
        }
        // The visible item is local. Only a speculative neighbor can contact the server.
        let initialHeads = headCount.value
        service.open(item: list[0], in: [list[0], hugeItem])
        for _ in 0..<100 {
            if case .loaded = service.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .loaded = service.state else {
            try expect(false, "Local foreground preview did not settle")
            return
        }
        service.close()
        try await Task.sleep(for: .milliseconds(250))
        try expect(headCount.value == initialHeads, "Closing a preview cancels deferred neighbor requests")
        service.open(item: list[0], in: [list[0], hugeItem])
        for _ in 0..<100 where headCount.value == initialHeads {
            try await Task.sleep(for: .milliseconds(20))
        }
        try expect(headCount.value > initialHeads, "A settled preview still checks its neighbor")
        service.close()
        print("OK: PreviewService 2 GB confirmation gate & rapid switch")
    }

    @MainActor
    static func testAcceptanceScenarios50PhotosVersionChangeCancelOfflineAndHistoryIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-accept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = PreviewCache(rootURL: dir.appendingPathComponent("cache", isDirectory: true))
        let historyStore = DownloadHistoryStore(fileURL: dir.appendingPathComponent("download-history.json"))
        let service = PreviewService(reader: RemoteFileReader(), cache: cache)

        // 1 & 2. 50 photos on local/SSD directory + arrow navigation
        let photoDir = dir.appendingPathComponent("ssd", isDirectory: true)
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        var items: [PreviewableItem] = []
        for i in 1...50 {
            let entryURL = photoDir.appendingPathComponent("img-\(i).jpg")
            try makeSolidJPEG(width: 90 + i, height: 70).write(to: entryURL)
            let entry = LocalFileEntry(url: entryURL, name: "img-\(i).jpg", isDirectory: false, size: nil)
            if let mapped = PreviewableItem.fromLocalEntry(entry) {
                items.append(mapped)
            }
        }
        try expect(items.count == 50, "50 previewable items prepared")
        // Verify folders & unsupported files are skipped
        try expect(PreviewableItem.fromLocalEntry(LocalFileEntry(url: photoDir, name: "folder", isDirectory: true, size: nil)) == nil, "Folder skipped")
        try expect(PreviewableItem.fromLocalEntry(LocalFileEntry(url: photoDir.appendingPathComponent("archive.zip"), name: "archive.zip", isDirectory: false, size: 100)) == nil, "ZIP skipped")

        service.open(item: items[0], in: items)
        try await Task.sleep(for: .milliseconds(250))
        service.next()
        try expect(service.currentIndex == 1, "Next arrow advances index")
        service.previous()
        try expect(service.currentIndex == 0, "Previous arrow rewinds index")
        for _ in 0..<49 { service.next() }
        try expect(service.currentIndex == 49, "Arrow navigation reaches 50th photo")

        // 7. Reopening same item hits PreviewCache cleanly (bytesTransferred == 0)
        service.selectIndex(0)
        try await Task.sleep(for: .milliseconds(200))
        if case .loaded(let cachedDoc) = service.state {
            try expect(cachedDoc.sourceTier == .cache && cachedDoc.bytesTransferred == 0, "Reopen served from PreviewCache")
        } else {
            try expect(false, "Expected cache hit on reopen")
        }

        // 8. Cloud version change invalidates cached preview
        let targetFile = photoDir.appendingPathComponent("versioned.jpg")
        try makeSolidJPEG(width: 111, height: 90).write(to: targetFile)
        let verItem1 = PreviewableItem.fromLocalEntry(LocalFileEntry(url: targetFile, name: "versioned.jpg", isDirectory: false, size: nil))!
        service.open(item: verItem1, in: [verItem1])
        try await Task.sleep(for: .milliseconds(250))
        if case .loaded(let v1Doc) = service.state {
            try expect(v1Doc.originalWidth == 111, "Version 1 loaded")
        } else {
            try expect(false, "Expected v1Doc loaded")
        }
        try await Task.sleep(for: .milliseconds(50))
        try makeSolidJPEG(width: 222, height: 90).write(to: targetFile)
        service.open(item: verItem1, in: [verItem1])
        try await Task.sleep(for: .milliseconds(250))
        if case .loaded(let v2Doc) = service.state {
            try expect(v2Doc.originalWidth == 222 && v2Doc.sourceTier != .cache, "Updated version re-fetches instead of stale cache (width=\(String(describing: v2Doc.originalWidth)), tier=\(v2Doc.sourceTier))")
        } else {
            try expect(false, "Expected v2Doc loaded")
        }

        // 9. Closing viewer during load cancels cleanly
        service.selectIndex(0)
        service.close()
        try expect(!service.isPresented && service.state == .idle, "Close resets state cleanly")

        // 10. Offline / unavailable file surfaces clean error
        let missingURL = photoDir.appendingPathComponent("missing.jpg")
        let missingItem = PreviewableItem(
            id: "missing",
            name: "missing.jpg",
            path: missingURL.path,
            size: nil,
            modified: nil,
            mimeType: "image/jpeg",
            format: .jpeg,
            target: .local(url: missingURL),
            storageItem: nil,
            localURL: missingURL
        )
        service.open(item: missingItem, in: [missingItem])
        try await Task.sleep(for: .milliseconds(150))
        if case .failed = service.state {
            // expected
        } else {
            try expect(false, "Offline/missing item must fail cleanly")
        }

        // 14 & 15. Cache clear empties disk cache & DownloadHistoryStore stays empty
        let beforeClear = await cache.stats()
        try expect(beforeClear.totalBytes > 0, "Cache holds preview entries")
        _ = await cache.clearAll()
        let afterClear = await cache.stats()
        try expect(afterClear.totalBytes == 0, "Cache clear empties disk usage")
        try expect(historyStore.loadWithLaunchStatus().isEmpty, "No preview records exist in DownloadHistoryStore")

        // 16. Download Original triggers callback
        var downloadedID: String?
        service.open(item: items[0], in: items) { chosen in
            downloadedID = chosen.id
        }
        service.downloadCurrentOriginal()
        try expect(downloadedID == items[0].id, "Download Original delegates to standard queue")
        print("OK: Acceptance 50-photo, version invalidation, cancel, offline, cache clear, history isolation")
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = 0
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return raw
    }
    func increment() {
        lock.lock(); defer { lock.unlock() }
        raw += 1
    }
}

private final class PortBox: @unchecked Sendable {
    var port: UInt16 = 0
}
