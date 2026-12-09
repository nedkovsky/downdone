import CryptoKit
import Darwin
import Foundation

struct LANIdentity: Sendable {
    let id: String
    let name: String
    let os: String
    var signingKey: Curve25519.Signing.PrivateKey? = nil

    static func normalizedID(_ value: String) -> String? {
        if let id = UUID(uuidString: value) { return id.uuidString.lowercased() }
        guard (22...64).contains(value.utf8.count),
              let bytes = try? P2PCrypto.base64UrlDecode(value), (16...48).contains(bytes.count) else {
            return nil
        }
        return value
    }

    static func isValidName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            name.utf8.count <= 120 &&
            !name.unicodeScalars.contains(where: isForbiddenText)
    }

    static func isForbiddenText(_ scalar: UnicodeScalar) -> Bool {
        P2PPathPolicy.isForbiddenControlOrBiDi(scalar) ||
            CharacterSet.controlCharacters.contains(scalar) ||
            CharacterSet.newlines.contains(scalar)
    }
}

struct LANOffer: Codable, Sendable {
    let senderID: String
    let senderName: String
    let os: String
    let shareName: String
    let fileCount: Int
    let totalBytes: UInt64
    let preview: [String]
    let isMultiFile: Bool
    let directoryCount: Int
    var deviceKey: Data?
    var deviceProof: Data?

    init(senderID: String, senderName: String, os: String, shareName: String,
         fileCount: Int, totalBytes: UInt64, preview: [String], isMultiFile: Bool,
         directoryCount: Int = 0) {
        self.senderID = senderID
        self.senderName = senderName
        self.os = os
        self.shareName = shareName
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.preview = preview
        self.isMultiFile = isMultiFile
        self.directoryCount = directoryCount
    }
}

enum LANMessage {
    static let offer: UInt8 = 0x30
    static let ready: UInt8 = 0x31
    static let accept: UInt8 = 0x32
    static let decline: UInt8 = 0x33
    static let manifestBatch: UInt8 = 0x34
    static let fileVerified: UInt8 = 0x35
    static let delivered: UInt8 = 0x36
    static let deliveryReceived: UInt8 = 0x37
    static let directoryBatch: UInt8 = 0x38
    static let notesSync: UInt8 = 0x39
}

enum LANIncomingResult: Sendable {
    case file(URL)
    case notesSynced
}

struct LANChannel: Sendable {
    private let connection: LANConnection
    private let keys: LANKeys
    var code: String { keys.code }
    var senderProofMessage: Data {
        Data("DownDone-LAN-v1/sender-proof/".utf8) + keys.transcript
    }

    static func open(_ connection: LANConnection, role: P2PRole) async throws -> LANChannel {
        let handshake = LANHandshake(role: role)
        let peerCommitment: Data
        let peerReveal: Data
        if role == .sender {
            try await connection.send(handshake.commitment)
            peerCommitment = try await connection.receive()
            guard peerCommitment.count == 32 else { throw LANError.protocolViolation }
            try await connection.send(handshake.reveal)
            peerReveal = try await connection.receive()
        } else {
            peerCommitment = try await connection.receive()
            guard peerCommitment.count == 32 else { throw LANError.protocolViolation }
            try await connection.send(handshake.commitment)
            peerReveal = try await connection.receive()
            let keys = try handshake.establish(peerCommitment: peerCommitment, peerReveal: peerReveal)
            try await connection.send(handshake.reveal)
            return LANChannel(connection: connection, keys: keys)
        }
        let keys = try handshake.establish(peerCommitment: peerCommitment, peerReveal: peerReveal)
        return LANChannel(connection: connection, keys: keys)
    }

    func send(_ plaintext: Data) async throws {
        try await connection.send(keys.encrypt(plaintext))
    }

    func sendBatch(_ plaintexts: [Data]) async throws {
        var bytes = Data()
        for plaintext in plaintexts {
            bytes.append(try LANFrame.encode(keys.encrypt(plaintext)))
        }
        try await connection.sendEncoded(bytes)
    }

    /// Queues a batch without waiting for its completion; the connection keeps
    /// at most 8 MiB in flight and applies socket backpressure.
    func sendBatchQueued(_ plaintexts: [Data]) async throws {
        var bytes = Data()
        for plaintext in plaintexts {
            bytes.append(try LANFrame.encode(keys.encrypt(plaintext)))
        }
        try await connection.sendEncodedQueued(bytes)
    }

    func flushQueuedSends() async throws {
        try await connection.finishQueuedSends()
    }

    func receive(timeout: Duration = .seconds(30)) async throws -> Data {
        try await keys.decrypt(connection.receive(timeout: timeout))
    }

    func expect(_ type: UInt8) async throws {
        guard try await receive() == Data([type]) else { throw LANError.protocolViolation }
    }

    func close() { connection.close() }
}

enum LANTransfer {
    static let chunkSize = 256 * 1024
    // Four 256 KiB chunks per batch; batches are queued and the connection keeps
    // up to 8 MiB in flight, so the socket stays full without unbounded memory.
    private static let chunksPerSend = 4
    static let approvalSeconds = 60
    private static let manifestBatchSize = 128
    private static let previewSize = 8

    typealias Progress = @Sendable (UInt64, UInt64) async -> Void

    /// Expected per-file digests. The sender registers a digest just before it
    /// sends FILE_COMPLETE; the concurrent acknowledgement reader compares the
    /// receiver's reply against it.
    final class LANAckRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var expected: [UInt32: Data] = [:]
        private var verified: Set<UInt32> = []

        func expect(fileID: UInt32, digest: Data) {
            lock.lock()
            expected[fileID] = digest
            lock.unlock()
        }

        func accept(fileID: UInt32, digest: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard expected[fileID] == digest, verified.insert(fileID).inserted else { return false }
            return true
        }

        func isComplete(count: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return expected.count == count && verified.count == count
        }
    }

    private static func readAcknowledgements(
        channel: LANChannel, registry: LANAckRegistry, fileCount: Int
    ) async throws {
        while true {
            let message = try await channel.receive(timeout: .seconds(24 * 60 * 60))
            if message == Data([LANMessage.delivered]) {
                guard registry.isComplete(count: fileCount) else { throw LANError.protocolViolation }
                return
            }
            guard let (fileID, digest) = parseDigestFrame(message),
                  registry.accept(fileID: fileID, digest: digest) else {
                throw LANError.protocolViolation
            }
        }
    }

    static func send(
        over connection: LANConnection,
        prepared: P2PPreparedShare,
        identity: LANIdentity,
        confirmation: @escaping @Sendable (String) async throws -> Bool,
        progress: @escaping Progress = { _, _ in }
    ) async throws {
        defer { connection.close() }
        let manifest = prepared.manifest
        try validateManifest(manifest, directories: prepared.directories)
        var offer = LANOffer(
            senderID: identity.id, senderName: identity.name, os: identity.os,
            shareName: manifest.shareName, fileCount: manifest.files.count, totalBytes: manifest.totalSize,
            preview: Array(manifest.files.prefix(previewSize).map(\.relPath)), isMultiFile: manifest.isMultiFile,
            directoryCount: prepared.directories.count
        )
        try validateOffer(offer)
        let channel = try await LANChannel.open(connection, role: .sender)
        if let key = identity.signingKey {
            offer.deviceKey = key.publicKey.rawRepresentation
            offer.deviceProof = try key.signature(for: channel.senderProofMessage)
        }
        try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.offer, payload: offer))
        try await confirmSending(channel, confirmation: confirmation)

        try await sendBatches(prepared.directories, type: LANMessage.directoryBatch, over: channel)
        try await sendBatches(manifest.files, type: LANMessage.manifestBatch, over: channel)

        var sent: UInt64 = 0
        await progress(0, manifest.totalSize)
        // The receiver may acknowledge files while we are still sending the next
        // one. Drain those acknowledgements concurrently so a full TCP receive
        // buffer cannot stall the receiver and, in turn, the data stream.
        let acknowledgements = LANAckRegistry()
        let ackReader = Task {
            try await readAcknowledgements(
                channel: channel, registry: acknowledgements, fileCount: manifest.files.count
            )
        }
        defer { ackReader.cancel() }
        do {
            for entry in manifest.files {
                guard let snapshot = prepared.filesById[entry.id],
                      snapshot.size == entry.size, snapshot.relPath == entry.relPath else {
                    throw LANError.protocolViolation
                }
                try await sendFile(snapshot, channel: channel, base: sent, total: manifest.totalSize,
                                   progress: progress, registry: acknowledgements)
                sent += entry.size
            }
            try await channel.flushQueuedSends()
            try await ackReader.value
        } catch {
            ackReader.cancel()
            channel.close()
            throw error
        }
        // The receiver has published at this point. The closing receipt prevents an early TCP reset
        // from racing its successful delivery acknowledgement.
        try? await channel.send(Data([LANMessage.deliveryReceived]))
    }

    static func syncNotes(
        over connection: LANConnection,
        local: LANNotesPayload
    ) async throws -> LANNotesPayload {
        defer { connection.close() }
        let validatedLocal = try LANNotesPolicy.validatePayload(local)
        let encoded = try P2PCrypto.encodeJsonInner(LANMessage.notesSync, payload: validatedLocal)
        guard encoded.count <= LANNotesPolicy.maxSyncPayloadBytes else { throw LANError.invalidFrame }
        let channel = try await LANChannel.open(connection, role: .sender)
        try await channel.send(encoded)
        let replyFrame = try await channel.receive(timeout: .seconds(10))
        guard replyFrame.count <= LANNotesPolicy.maxSyncPayloadBytes else { throw LANError.invalidFrame }
        let remote = try P2PCrypto.decodeJsonInner(
            replyFrame, expectedType: LANMessage.notesSync, as: LANNotesPayload.self
        )
        return try LANNotesPolicy.validatePayload(remote)
    }

    static func receive(
        over connection: LANConnection,
        approval: @escaping @Sendable (LANOffer, String) async throws -> URL?,
        progress: @escaping Progress = { _, _ in }
    ) async throws -> URL {
        defer { connection.close() }
        let channel = try await LANChannel.open(connection, role: .receiver)
        let firstFrame = try await channel.receive()
        return try await receiveOffer(firstFrame, over: channel, approval: approval, progress: progress)
    }

    static func receiveIncoming(
        over connection: LANConnection,
        approval: @escaping @Sendable (LANOffer, String) async throws -> URL?,
        progress: @escaping Progress = { _, _ in },
        onNotesSync: @escaping @Sendable (LANNotesPayload) async throws -> LANNotesPayload
    ) async throws -> LANIncomingResult {
        defer { connection.close() }
        let channel = try await LANChannel.open(connection, role: .receiver)
        let firstFrame = try await channel.receive(timeout: .seconds(15))
        guard let messageType = firstFrame.first else { throw LANError.protocolViolation }
        if messageType == LANMessage.notesSync {
            guard firstFrame.count <= LANNotesPolicy.maxSyncPayloadBytes else { throw LANError.invalidFrame }
            let remote = try P2PCrypto.decodeJsonInner(
                firstFrame, expectedType: LANMessage.notesSync, as: LANNotesPayload.self
            )
            let validatedRemote = try LANNotesPolicy.validatePayload(remote)
            let reply = try await onNotesSync(validatedRemote)
            let validatedReply = try LANNotesPolicy.validatePayload(reply)
            let encodedReply = try P2PCrypto.encodeJsonInner(LANMessage.notesSync, payload: validatedReply)
            guard encodedReply.count <= LANNotesPolicy.maxSyncPayloadBytes else { throw LANError.invalidFrame }
            try await channel.send(encodedReply)
            return .notesSynced
        }
        let delivered = try await receiveOffer(firstFrame, over: channel, approval: approval, progress: progress)
        return .file(delivered)
    }

    private static func receiveOffer(
        _ firstFrame: Data,
        over channel: LANChannel,
        approval: @escaping @Sendable (LANOffer, String) async throws -> URL?,
        progress: @escaping Progress
    ) async throws -> URL {
        var offer = try P2PCrypto.decodeJsonInner(firstFrame, expectedType: LANMessage.offer, as: LANOffer.self)
        try validateOffer(offer)
        // Only a key verified against this connection can reach the approval callback.
        let verifiedKey = offer.deviceKey.flatMap { rawKey -> Data? in
            guard let proof = offer.deviceProof,
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey),
                  key.isValidSignature(proof, for: channel.senderProofMessage) else { return nil }
            return rawKey
        }
        offer.deviceKey = verifiedKey
        offer.deviceProof = nil
        let destination = try await approveReceiving(channel, offer: offer, approval: approval)
        try Task.checkCancellation()
        let staging = try LANStaging(destination: destination, totalBytes: offer.totalBytes)
        try await channel.send(Data([LANMessage.accept]))

        let (manifest, directories) = try await receiveManifest(channel, offer: offer)
        for path in directories {
            try Task.checkCancellation()
            try staging.createDirectory(path)
        }
        var received: UInt64 = 0
        await progress(0, manifest.totalSize)
        for entry in manifest.files {
            try await receiveFile(entry, staging: staging, channel: channel, base: received,
                                  total: manifest.totalSize, progress: progress)
            received += entry.size
        }
        try Task.checkCancellation()
        // Files are acknowledged as soon as their content hash matches; durability
        // is enforced once, just before the staging tree becomes visible.
        try await staging.finishPendingSyncs()
        let url = try staging.publish(manifest)
        // Once published the receive is complete even if the sender drops before reading the receipt.
        if (try? await channel.send(Data([LANMessage.delivered]))) != nil {
            _ = try? await channel.receive(timeout: .seconds(3))
        }
        return url
    }

    private static func confirmSending(
        _ channel: LANChannel,
        confirmation: @escaping @Sendable (String) async throws -> Bool
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                guard try await confirmation(channel.code) else { throw LANError.codeMismatch }
                try await channel.send(Data([LANMessage.ready]))
            }
            group.addTask {
                let message = try await channel.receive(timeout: .seconds(approvalSeconds + 5))
                if message == Data([LANMessage.decline]) { throw LANError.declined }
                guard message == Data([LANMessage.accept]) else { throw LANError.protocolViolation }
            }
            do {
                for _ in 0..<2 { _ = try await group.next() }
            } catch {
                group.cancelAll()
                channel.close()
                throw error
            }
        }
    }

    private static func approveReceiving(
        _ channel: LANChannel, offer: LANOffer,
        approval: @escaping @Sendable (LANOffer, String) async throws -> URL?
    ) async throws -> URL {
        try await withThrowingTaskGroup(of: URL?.self) { group in
            group.addTask {
                guard let destination = try await approval(offer, channel.code) else {
                    try await channel.send(Data([LANMessage.decline]))
                    throw LANError.declined
                }
                return destination
            }
            group.addTask {
                guard try await channel.receive(timeout: .seconds(approvalSeconds)) == Data([LANMessage.ready]) else {
                    throw LANError.protocolViolation
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(approvalSeconds))
                throw LANError.timedOut
            }
            defer { group.cancelAll() }
            do {
                var destination: URL?
                for _ in 0..<2 {
                    if let result = try await group.next(), let result { destination = result }
                }
                guard let destination else { throw LANError.protocolViolation }
                return destination
            } catch {
                channel.close()
                throw error
            }
        }
    }

    private static func validateOffer(_ offer: LANOffer) throws {
        guard LANIdentity.normalizedID(offer.senderID) != nil,
              LANIdentity.isValidName(offer.senderName),
              offer.os == "macos" || offer.os == "windows",
              (0...P2PFileManifestBuilder.maxFiles).contains(offer.fileCount),
              (0...P2PFileManifestBuilder.maxFiles).contains(offer.directoryCount),
              offer.totalBytes <= UInt64(Int64.max),
              offer.fileCount > 0 || offer.totalBytes == 0,
              offer.isMultiFile || (offer.fileCount == 1 && offer.directoryCount == 0),
              offer.preview.count == min(offer.fileCount, previewSize) else {
            throw LANError.protocolViolation
        }
        try validateComponent(P2PPathPolicy.validateShareName(offer.shareName))
        for path in offer.preview {
            for component in try P2PPathPolicy.validateRelPath(path) { try validateComponent(component) }
        }
        guard offer.isMultiFile || offer.preview == [offer.shareName] else { throw LANError.protocolViolation }
    }

    static func singleFileManifest(name: String, size: UInt64) throws -> P2PManifest {
        let manifest = P2PManifest(shareName: name, totalSize: size, isMultiFile: false,
                                   files: [P2PFileEntry(id: 0, relPath: name, size: size)])
        try validateManifest(manifest)
        return manifest
    }

    static func validateManifest(_ manifest: P2PManifest, directories: [String] = []) throws {
        if manifest.files.isEmpty {
            guard manifest.version == 1, manifest.isMultiFile, manifest.totalSize == 0, manifest.resumeToken == nil else {
                throw LANError.protocolViolation
            }
        } else {
            _ = try P2PCrypto.validateManifest(manifest, mode: P2PWire.modeResume)
        }
        try validateComponent(P2PPathPolicy.validateShareName(manifest.shareName))
        guard directories.count <= P2PFileManifestBuilder.maxFiles,
              manifest.isMultiFile || (directories.isEmpty && manifest.files.first?.relPath == manifest.shareName) else {
            throw LANError.protocolViolation
        }
        // Store each normalized directory spelling separately to prevent file-directory and case collisions.
        let files = Set(manifest.files.map { P2PPathPolicy.normalizedCollisionKey($0.relPath) })
        var directorySpellings: [String: String] = [:]
        func checkDirectories(_ components: ArraySlice<String>) throws {
            var path = ""
            for component in components {
                try validateComponent(component)
                path = path.isEmpty ? component : path + "/" + component
                let key = P2PPathPolicy.normalizedCollisionKey(path)
                guard !files.contains(key), directorySpellings[key, default: path] == path else {
                    throw LANError.protocolViolation
                }
                guard directorySpellings[key] != nil || directorySpellings.count < P2PFileManifestBuilder.maxFiles else {
                    throw LANError.protocolViolation
                }
                directorySpellings[key] = path
            }
        }
        var namedDirectories: Set<String> = []
        for path in directories {
            let components = try P2PPathPolicy.validateRelPath(path)
            guard components.count <= 64,
                  namedDirectories.insert(P2PPathPolicy.normalizedCollisionKey(path)).inserted else {
                throw LANError.protocolViolation
            }
            try checkDirectories(components[...])
        }
        for (index, file) in manifest.files.enumerated() {
            guard file.id == UInt32(index) else { throw LANError.protocolViolation }
            let components = try P2PPathPolicy.validateRelPath(file.relPath)
            guard components.count <= 64 else { throw LANError.protocolViolation }
            try checkDirectories(components.dropLast())
            try validateComponent(components[components.count - 1])
        }
    }

    private static let reservedWindowsNames: Set<String> = Set(
        ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"] +
            ["COM", "LPT"].flatMap { prefix in
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].map { prefix + $0 }
            }
    )

    private static func validateComponent(_ name: String) throws {
        let stem = String(decoding: name.utf8.prefix { $0 != 0x2e }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces).uppercased()
        guard name.utf8.last != 0x2e, name.utf8.last != 0x20,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "<>:\"|?*")) == nil,
              !name.unicodeScalars.contains(where: LANIdentity.isForbiddenText),
              !reservedWindowsNames.contains(stem) else {
            throw P2PShareError.pathRejected(L10n.f("Invalid transfer name: %@", name))
        }
    }

    private static func sendBatches<T: Encodable>(
        _ items: [T], type: UInt8, over channel: LANChannel
    ) async throws {
        for start in stride(from: 0, to: items.count, by: manifestBatchSize) {
            let batch = items[start..<min(start + manifestBatchSize, items.count)]
            try await channel.send(P2PCrypto.encodeJsonInner(type, payload: Array(batch)))
        }
    }

    private static func receiveBatches<T: Decodable>(
        _ channel: LANChannel, type: UInt8, count: Int, validate: (T) throws -> Void
    ) async throws -> [T] {
        var items: [T] = []
        while items.count < count {
            let batch = try await P2PCrypto.decodeJsonInner(channel.receive(), expectedType: type, as: [T].self)
            guard !batch.isEmpty, batch.count <= min(manifestBatchSize, count - items.count) else {
                throw LANError.protocolViolation
            }
            // Validate each path before retaining the batch, so malformed input cannot accumulate.
            for item in batch { try validate(item) }
            items.append(contentsOf: batch)
        }
        return items
    }

    private static func receiveManifest(
        _ channel: LANChannel, offer: LANOffer
    ) async throws -> (P2PManifest, [String]) {
        let directories: [String] = try await receiveBatches(channel, type: LANMessage.directoryBatch,
                                                             count: offer.directoryCount) {
            try P2PPathPolicy.validateRelPath($0)
        }
        let entries: [P2PFileEntry] = try await receiveBatches(channel, type: LANMessage.manifestBatch,
                                                               count: offer.fileCount) {
            try P2PPathPolicy.validateRelPath($0.relPath)
        }
        guard entries.prefix(previewSize).map(\.relPath) == offer.preview else { throw LANError.protocolViolation }
        let manifest = P2PManifest(shareName: offer.shareName, totalSize: offer.totalBytes,
                                   isMultiFile: offer.isMultiFile, files: entries)
        try validateManifest(manifest, directories: directories)
        return (manifest, directories)
    }

    private static func sendFile(
        _ snapshot: P2PFileSnapshot, channel: LANChannel, base: UInt64, total: UInt64, progress: Progress,
        registry: LANAckRegistry
    ) async throws {
        let fd = try P2PFileManifestBuilder.openVerifiedReadDescriptor(for: snapshot, forbidParentSymlinks: true)
        defer { close(fd) }
        var hash = SHA256()
        var offset: UInt64 = 0
        // Re-checking inode/ctime on every 256 KiB chunk costs two stat calls per
        // chunk. A mutation is still detected before publication; check every
        // 8 MiB instead of every chunk to cut syscall overhead.
        let chunksPerSourceCheck = 32
        var chunksSinceSourceCheck = 0
        while offset < snapshot.size {
            try Task.checkCancellation()
            var frames: [Data] = []
            for _ in 0..<chunksPerSend where offset < snapshot.size {
                try Task.checkCancellation()
                if chunksSinceSourceCheck == 0 {
                    try verifySource(fd, snapshot: snapshot)
                }
                chunksSinceSourceCheck = (chunksSinceSourceCheck + 1) % chunksPerSourceCheck
                let chunk = try readChunk(fd, maximum: Int(min(UInt64(chunkSize), snapshot.size - offset)),
                                          path: snapshot.relPath)
                hash.update(data: chunk)
                frames.append(P2PCrypto.encodeChunkInner(fileId: snapshot.fileId, offset: offset, payload: chunk))
                offset += UInt64(chunk.count)
            }
            try await channel.sendBatchQueued(frames)
            await progress(base + offset, total)
        }
        try verifySource(fd, snapshot: snapshot)
        let digest = Data(hash.finalize())
        let completed = P2PFileCompletePayload(fileId: snapshot.fileId, totalBytes: snapshot.size,
                                              sha256: P2PCrypto.bytesToHex(digest))
        registry.expect(fileID: snapshot.fileId, digest: digest)
        try await channel.send(P2PCrypto.encodeJsonInner(P2PWire.innerFileComplete, payload: completed))
    }

    private static func verifySource(_ fd: Int32, snapshot: P2PFileSnapshot) throws {
        try P2PFileManifestBuilder.verifyDescriptor(fd, against: snapshot)
        var st = stat()
        guard lstat(snapshot.localURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_ino == snapshot.inode, st.st_dev == snapshot.device,
              st.st_ctimespec.tv_sec == snapshot.ctimeSec, st.st_ctimespec.tv_nsec == snapshot.ctimeNsec else {
            throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
        }
    }

    private static func readChunk(_ fd: Int32, maximum: Int, path: String) throws -> Data {
        var data = Data(count: maximum)
        let count = data.withUnsafeMutableBytes { bytes in
            var result: Int
            repeat { result = read(fd, bytes.baseAddress, maximum) } while result < 0 && errno == EINTR
            return result
        }
        guard count > 0 else { throw P2PShareError.fileModifiedTOCTOU(path) }
        data.count = count
        return data
    }

    private static func receiveFile(
        _ entry: P2PFileEntry, staging: LANStaging, channel: LANChannel,
        base: UInt64, total: UInt64, progress: Progress
    ) async throws {
        let fd = try staging.createFile(entry)
        var handedOff = false
        defer { if !handedOff { close(fd) } }
        var hash = SHA256()
        var offset: UInt64 = 0
        while offset < entry.size {
            let chunk = try await P2PCrypto.decodeChunkInner(channel.receive())
            guard chunk.fileId == entry.id, chunk.offset == offset, chunk.length <= UInt32(chunkSize),
                  UInt64(chunk.length) <= entry.size - offset else { throw LANError.protocolViolation }
            try LANStaging.write(chunk.payload, to: fd)
            hash.update(data: chunk.payload)
            offset += UInt64(chunk.length)
            await progress(base + offset, total)
        }
        let completed = try await P2PCrypto.decodeJsonInner(
            channel.receive(), expectedType: P2PWire.innerFileComplete, as: P2PFileCompletePayload.self
        )
        let digest = Data(hash.finalize())
        guard completed.fileId == entry.id, completed.totalBytes == entry.size,
              completed.sha256 == P2PCrypto.bytesToHex(digest) else { throw LANError.protocolViolation }
        // Content is verified in memory; acknowledge right away so the sender can
        // continue. The fsync is moved off the critical path and awaited once
        // before the staging tree is published.
        try await channel.send(digestFrame(fileID: entry.id, digest: digest))
        await staging.finishFile(fd)
        handedOff = true
    }

    private static func parseDigestFrame(_ message: Data) -> (UInt32, Data)? {
        guard message.count == 1 + 4 + 32, message.first == LANMessage.fileVerified else { return nil }
        let fileID = P2PCrypto.readUInt32BE(message, offset: message.startIndex + 1)
        return (fileID, Data(message[(message.startIndex + 5)...]))
    }

    private static func digestFrame(fileID: UInt32, digest: Data) -> Data {
        var frame = Data([LANMessage.fileVerified])
        P2PCrypto.appendUInt32BE(&frame, fileID)
        frame.append(digest)
        return frame
    }
}
