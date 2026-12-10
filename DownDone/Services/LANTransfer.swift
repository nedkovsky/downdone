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
    /// Stable identifier of this transfer, used to match resume state on both sides.
    var transferID: String?
    /// Advertised by builds that can continue an interrupted transfer.
    var supportsResume: Bool?

    init(senderID: String, senderName: String, os: String, shareName: String,
         fileCount: Int, totalBytes: UInt64, preview: [String], isMultiFile: Bool,
         directoryCount: Int = 0, transferID: String? = nil, supportsResume: Bool? = nil) {
        self.senderID = senderID
        self.senderName = senderName
        self.os = os
        self.shareName = shareName
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.preview = preview
        self.isMultiFile = isMultiFile
        self.directoryCount = directoryCount
        self.transferID = transferID
        self.supportsResume = supportsResume
    }
}

/// In-memory resume state kept by the receiver while a transfer is interrupted.
struct LANReceiverResumeState: Sendable {
    let transferID: String
    let manifestHash: String
    let peerID: String
    let senderID: String
    let manifest: P2PManifest
    let directories: [String]
    let staging: LANStaging
    let destination: URL
    var completedCount: Int
    var completedBytes: UInt64
}

/// Result of matching a resume request against locally kept state.
struct LANResumeSession: Sendable {
    enum Role: Sendable {
        case send(LANSenderResumeState)
        case receive(LANReceiverResumeState)
    }
    let role: Role
    let progress: @Sendable (UInt64, UInt64) async -> Void
}

/// In-memory resume state kept by the original sender.
struct LANSenderResumeState: Sendable {
    let transferID: String
    let manifestHash: String
    let peerID: String
    let prepared: P2PPreparedShare
    let identity: LANIdentity
}

/// Internal signal that the file loop stopped mid-transfer.
struct LANInterruptedTransfer: Error {
    let completedCount: Int
    let completedBytes: UInt64
    let underlying: Error
}

/// Thrown when an interrupted receive can be continued later.
struct LANTransferInterrupted: Error {
    let state: LANReceiverResumeState
}

/// Sent over a fresh connection to continue an interrupted transfer.
struct LANResumeRequest: Codable, Sendable, Equatable {
    /// "sender" — the initiator will send the remaining data;
    /// "receiver" — the initiator asks the original sender to send it.
    let direction: String
    let transferID: String
    let manifestHash: String
    let senderID: String
    /// Receiver-side progress when the initiator is the data receiver.
    let completedCount: Int?
}

struct LANResumeStatePayload: Codable, Sendable, Equatable {
    let accepted: Bool
    let completedCount: Int
    let completedBytes: UInt64
    let reason: String?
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
    static let acceptResume: UInt8 = 0x3A
    static let resumeRequest: UInt8 = 0x3B
    static let resumeState: UInt8 = 0x3C
}

enum LANIncomingResult: Sendable {
    case file(URL)
    case sent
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

    @discardableResult
    static func send(
        over connection: LANConnection,
        prepared: P2PPreparedShare,
        identity: LANIdentity,
        confirmation: @escaping @Sendable (String) async throws -> Bool,
        progress: @escaping Progress = { _, _ in },
        transferID: String? = nil,
        supportsResume: Bool = false,
        onResumeSupport: (@Sendable (Bool) async -> Void)? = nil
    ) async throws -> Bool {
        defer { connection.close() }
        let manifest = prepared.manifest
        try validateManifest(manifest, directories: prepared.directories)
        var offer = LANOffer(
            senderID: identity.id, senderName: identity.name, os: identity.os,
            shareName: manifest.shareName, fileCount: manifest.files.count, totalBytes: manifest.totalSize,
            preview: Array(manifest.files.prefix(previewSize).map(\.relPath)), isMultiFile: manifest.isMultiFile,
            directoryCount: prepared.directories.count,
            transferID: transferID, supportsResume: supportsResume ? true : nil
        )
        try validateOffer(offer)
        let channel = try await LANChannel.open(connection, role: .sender)
        if let key = identity.signingKey {
            offer.deviceKey = key.publicKey.rawRepresentation
            offer.deviceProof = try key.signature(for: channel.senderProofMessage)
        }
        try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.offer, payload: offer))
        let peerSupportsResume = try await confirmSending(channel, confirmation: confirmation)
        await onResumeSupport?(peerSupportsResume)

        try await sendBatches(prepared.directories, type: LANMessage.directoryBatch, over: channel)
        try await sendBatches(manifest.files, type: LANMessage.manifestBatch, over: channel)
        try await streamSend(over: channel, prepared: prepared, startIndex: 0, baseBytes: 0, progress: progress)
        return peerSupportsResume
    }

    /// Streams files from `startIndex` over an already negotiated channel. Used
    /// both by a fresh transfer and by a resumed one.
    static func streamSend(
        over channel: LANChannel,
        prepared: P2PPreparedShare,
        startIndex: Int,
        baseBytes: UInt64,
        progress: @escaping Progress
    ) async throws {
        let manifest = prepared.manifest
        let remaining = Array(manifest.files.dropFirst(startIndex))
        var sent = baseBytes
        await progress(baseBytes, manifest.totalSize)
        let acknowledgements = LANAckRegistry()
        let ackReader = Task {
            try await readAcknowledgements(
                channel: channel, registry: acknowledgements, fileCount: remaining.count
            )
        }
        defer { ackReader.cancel() }
        do {
            for entry in remaining {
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

    static func resumeSend(
        over connection: LANConnection,
        state: LANSenderResumeState,
        progress: @escaping Progress
    ) async throws {
        defer { connection.close() }
        let channel = try await LANChannel.open(connection, role: .sender)
        let request = LANResumeRequest(
            direction: "sender", transferID: state.transferID,
            manifestHash: state.manifestHash, senderID: state.identity.id,
            completedCount: nil
        )
        try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.resumeRequest, payload: request))
        let reply = try await P2PCrypto.decodeJsonInner(
            channel.receive(timeout: .seconds(30)),
            expectedType: LANMessage.resumeState, as: LANResumeStatePayload.self
        )
        guard reply.accepted,
              (0...state.prepared.manifest.files.count).contains(reply.completedCount) else {
            throw LANError.protocolViolation
        }
        let startIndex = reply.completedCount
        let base = state.prepared.manifest.files.prefix(startIndex).reduce(UInt64(0)) { $0 + $1.size }
        try await streamSend(over: channel, prepared: state.prepared, startIndex: startIndex,
                             baseBytes: base, progress: progress)
    }

    static func resumeReceive(
        over connection: LANConnection,
        state: LANReceiverResumeState,
        progress: @escaping Progress
    ) async throws -> URL {
        defer { connection.close() }
        let channel = try await LANChannel.open(connection, role: .sender)
        let request = LANResumeRequest(
            direction: "receiver", transferID: state.transferID,
            manifestHash: state.manifestHash, senderID: state.senderID,
            completedCount: state.completedCount
        )
        try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.resumeRequest, payload: request))
        let reply = try await P2PCrypto.decodeJsonInner(
            channel.receive(timeout: .seconds(30)),
            expectedType: LANMessage.resumeState, as: LANResumeStatePayload.self
        )
        guard reply.accepted, reply.completedCount == state.completedCount else {
            throw LANError.protocolViolation
        }
        return try await continueReceive(
            over: channel, state: state, startIndex: state.completedCount,
            baseBytes: state.completedBytes, progress: progress
        )
    }

    private static func continueReceive(
        over channel: LANChannel,
        state: LANReceiverResumeState,
        startIndex: Int,
        baseBytes: UInt64,
        progress: @escaping Progress
    ) async throws -> URL {
        if startIndex < state.manifest.files.count {
            try state.staging.removeFile(state.manifest.files[startIndex])
        }
        do {
            return try await streamReceive(
                over: channel, staging: state.staging, manifest: state.manifest,
                startIndex: startIndex, baseBytes: baseBytes, progress: progress
            )
        } catch let interrupted as LANInterruptedTransfer {
            if interrupted.underlying is CancellationError { throw interrupted.underlying }
            throw LANTransferInterrupted(state: LANReceiverResumeState(
                transferID: state.transferID, manifestHash: state.manifestHash,
                peerID: state.peerID, senderID: state.senderID,
                manifest: state.manifest, directories: state.directories,
                staging: state.staging, destination: state.destination,
                completedCount: interrupted.completedCount,
                completedBytes: interrupted.completedBytes
            ))
        }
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
        onNotesSync: @escaping @Sendable (LANNotesPayload) async throws -> LANNotesPayload,
        resume: (@Sendable (LANResumeRequest) async -> LANResumeSession?)? = nil
    ) async throws -> LANIncomingResult {
        defer { connection.close() }
        let channel = try await LANChannel.open(connection, role: .receiver)
        let firstFrame = try await channel.receive(timeout: .seconds(15))
        guard let messageType = firstFrame.first else { throw LANError.protocolViolation }
        if messageType == LANMessage.resumeRequest {
            guard let resume else { throw LANError.protocolViolation }
            let request = try P2PCrypto.decodeJsonInner(
                firstFrame, expectedType: LANMessage.resumeRequest, as: LANResumeRequest.self
            )
            guard let session = await resume(request) else {
                let reason = L10n.t("The local connection was closed.")
                try? await channel.send(P2PCrypto.encodeJsonInner(
                    LANMessage.resumeState,
                    payload: LANResumeStatePayload(accepted: false, completedCount: 0,
                                                   completedBytes: 0, reason: reason)
                ))
                throw LANError.protocolViolation
            }
            switch session.role {
            case .send(let state):
                guard request.direction == "receiver",
                      let count = request.completedCount,
                      (0...state.prepared.manifest.files.count).contains(count) else {
                    throw LANError.protocolViolation
                }
                let base = state.prepared.manifest.files.prefix(count).reduce(UInt64(0)) { $0 + $1.size }
                try await channel.send(P2PCrypto.encodeJsonInner(
                    LANMessage.resumeState,
                    payload: LANResumeStatePayload(accepted: true, completedCount: count,
                                                   completedBytes: base, reason: nil)
                ))
                try await streamSend(over: channel, prepared: state.prepared, startIndex: count,
                                     baseBytes: base, progress: session.progress)
                return .sent
            case .receive(let state):
                guard request.direction == "sender" else { throw LANError.protocolViolation }
                try await channel.send(P2PCrypto.encodeJsonInner(
                    LANMessage.resumeState,
                    payload: LANResumeStatePayload(accepted: true,
                                                   completedCount: state.completedCount,
                                                   completedBytes: state.completedBytes, reason: nil)
                ))
                let url = try await continueReceive(
                    over: channel, state: state, startIndex: state.completedCount,
                    baseBytes: state.completedBytes, progress: session.progress
                )
                return .file(url)
            }
        }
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
        try await channel.send(Data([offer.supportsResume == true ? LANMessage.acceptResume : LANMessage.accept]))

        let (manifest, directories) = try await receiveManifest(channel, offer: offer)
        for path in directories {
            try Task.checkCancellation()
            try staging.createDirectory(path)
        }
        do {
            return try await streamReceive(
                over: channel, staging: staging, manifest: manifest,
                startIndex: 0, baseBytes: 0, progress: progress
            )
        } catch let interrupted as LANInterruptedTransfer {
            if interrupted.underlying is CancellationError { throw interrupted.underlying }
            guard offer.supportsResume == true, let transferID = offer.transferID else {
                throw interrupted.underlying
            }
            // Make the completed prefix durable before keeping it for a resume.
            try? await staging.finishPendingSyncs()
            throw LANTransferInterrupted(state: LANReceiverResumeState(
                transferID: transferID,
                manifestHash: manifestHash(manifest),
                peerID: offer.senderID,
                senderID: offer.senderID,
                manifest: manifest,
                directories: directories,
                staging: staging,
                destination: destination,
                completedCount: interrupted.completedCount,
                completedBytes: interrupted.completedBytes
            ))
        }
    }

    /// Receives files from `startIndex` into an existing staging directory and
    /// publishes the tree when everything is verified.
    static func streamReceive(
        over channel: LANChannel,
        staging: LANStaging,
        manifest: P2PManifest,
        startIndex: Int,
        baseBytes: UInt64,
        progress: @escaping Progress
    ) async throws -> URL {
        var received = baseBytes
        var completed = startIndex
        await progress(received, manifest.totalSize)
        do {
            for entry in manifest.files.dropFirst(startIndex) {
                try Task.checkCancellation()
                try await receiveFile(entry, staging: staging, channel: channel, base: received,
                                      total: manifest.totalSize, progress: progress)
                received += entry.size
                completed += 1
            }
        } catch {
            throw LANInterruptedTransfer(completedCount: completed, completedBytes: received, underlying: error)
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

    @discardableResult
    private static func confirmSending(
        _ channel: LANChannel,
        confirmation: @escaping @Sendable (String) async throws -> Bool
    ) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard try await confirmation(channel.code) else { throw LANError.codeMismatch }
                try await channel.send(Data([LANMessage.ready]))
                return false
            }
            group.addTask {
                let message = try await channel.receive(timeout: .seconds(approvalSeconds + 5))
                if message == Data([LANMessage.decline]) { throw LANError.declined }
                guard message == Data([LANMessage.accept]) || message == Data([LANMessage.acceptResume]) else {
                    throw LANError.protocolViolation
                }
                return message == Data([LANMessage.acceptResume])
            }
            do {
                var supportsResume = false
                for _ in 0..<2 {
                    if let value = try await group.next() { supportsResume = value }
                }
                return supportsResume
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
        if let transferID = offer.transferID {
            guard UUID(uuidString: transferID) != nil else { throw LANError.protocolViolation }
        }
        for path in offer.preview {
            for component in try P2PPathPolicy.validateRelPath(path) { try validateComponent(component) }
        }
        guard offer.isMultiFile || offer.preview == [offer.shareName] else { throw LANError.protocolViolation }
    }

    static func manifestHash(_ manifest: P2PManifest) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(manifest.shareName.utf8))
        hasher.update(data: Data("\u{0}".utf8))
        hasher.update(data: Data(String(manifest.totalSize).utf8))
        for file in manifest.files {
            hasher.update(data: Data("\u{0}".utf8))
            hasher.update(data: Data(String(file.id).utf8))
            hasher.update(data: Data("\u{0}".utf8))
            hasher.update(data: Data(file.relPath.utf8))
            hasher.update(data: Data("\u{0}".utf8))
            hasher.update(data: Data(String(file.size).utf8))
        }
        return P2PCrypto.bytesToHex(Data(hasher.finalize()))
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
