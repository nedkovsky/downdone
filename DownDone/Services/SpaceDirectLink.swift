import CryptoKit
import Foundation

struct SpaceDirectSignal: Sendable, Equatable {
    let transferId: String
    let grantId: String
    let kind: String
    let payload: String
    let mid: String?
    let signatureB64: String

    static func handles(_ type: String) -> Bool { type == "SPACE_TRANSFER_SIGNAL" }

    func encode() throws -> Data {
        var fields = ["type": "SPACE_TRANSFER_SIGNAL", "transfer_id": transferId, "grant_id": grantId,
                      "kind": kind, "payload": payload, "signature_b64": signatureB64]
        fields["mid"] = mid
        let data = try JSONEncoder().encode(fields)
        _ = try Self.decode(data)
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 32768 else { throw Bad.frame }
        let f = try JSONDecoder().decode([String:String].self, from: data)
        guard f.count == (f["mid"] == nil ? 6 : 7), handles(f["type"] ?? ""),
              let id = f["transfer_id"], let grant = f["grant_id"],
              SpaceFileStatus.isValidIdentifier(id, maxBytes: 128),
              SpaceFileStatus.isValidIdentifier(grant, maxBytes: 128),
              let kind = f["kind"], let text = f["payload"], !text.isEmpty, !text.utf8.contains(0),
              let sig = f["signature_b64"], try P2PCrypto.base64UrlDecode(sig).count == 64,
              !text.lowercased().split(whereSeparator: { $0.isWhitespace }).contains("relay")
        else { throw Bad.frame }
        if kind == "ice" {
            guard text.hasPrefix("candidate:"), text.utf8.count <= 2048,
                  !text.contains(where: { $0.isNewline }),
                  f["mid"].map({ SpaceFileStatus.isValidIdentifier($0, maxBytes: 64) }) ?? true
            else { throw Bad.frame }
        } else {
            guard ["offer","answer"].contains(kind), f["mid"] == nil, text.hasPrefix("v=0"),
                  text.contains("a=fingerprint:") else { throw Bad.frame }
        }
        return Self(transferId: id, grantId: grant, kind: kind, payload: text, mid: f["mid"], signatureB64: sig)
    }

    enum Bad: Error { case frame }
}

enum SpaceDirectEvent: Sendable {
    case signal(SpaceDirectSignal), ready, failed, response([String])
}

/// One dedicated connection per grant. SDP signatures pin the DTLS fingerprints.
/// A fresh signed challenge on the open channel confirms the remote device is live.
actor SpaceDirectLink {
    private let grant: SpaceTransferGrant
    private let identity: SharedSpaceDeviceIdentity
    private let peerKey: String
    private let servers: [String]
    private let emit: @Sendable (SpaceDirectEvent) async -> Void
    private let challenge = UUID().uuidString
    private var transport: (any P2PDataChannelTransport)?
    private var pump: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var closed = false
    private var ready = false
    private var remoteDescription = false
    private var remoteChallenge: String?
    private var source: SpaceDirectSource?
    private var outstanding = false
    private var candidates = 0
    private var requester: Bool { identity.deviceId == grant.requesterDeviceId }
    private var peer: String { requester ? grant.ownerDeviceId : grant.requesterDeviceId }

    init(grant: SpaceTransferGrant, identity: SharedSpaceDeviceIdentity, peerPublicKeyB64: String,
         iceServers: [String], onEvent: @escaping @Sendable (SpaceDirectEvent) async -> Void) {
        self.grant = grant
        self.identity = identity
        peerKey = peerPublicKeyB64
        servers = iceServers
        emit = onEvent
    }

    private func bytes(_ sender: String, _ kind: String, _ text: String, _ mid: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(["dd-space-direct-v1", grant.signatureB64, sender, kind, text, mid ?? ""])
    }

    func start() async {
        guard !closed, transport == nil else { return }
        #if DOWNDONE_WEBRTC_LINKED
        do {
            let label = "downdone-space-direct-v1"
            let pc = try P2PLibDataChannelTransport(iceServers: servers, expectedLabel: label)
            transport = pc
            pump = Task { [weak self] in
                for await event in pc.events {
                    guard !Task.isCancelled else { return }
                    await self?.handle(event)
                }
                await self?.fail()
            }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await self?.fail()
            }
            if requester { try pc.startOffer(channelLabel: label) }
        } catch { await fail() }
        #else
        await fail()
        #endif
    }

    func receive(_ signal: SpaceDirectSignal) async {
        guard !closed, signal.transferId == grant.transferId, signal.grantId == grant.grantId else { return }
        if transport == nil { await start() }
        guard let pc = transport else { return }
        do {
            try SharedSpaceCrypto.verifySignature(
                message: bytes(peer, signal.kind, signal.payload, signal.mid),
                signatureB64: signal.signatureB64, publicKeyB64: peerKey)
            if signal.kind == "ice" {
                guard candidates < 128 else { throw SpaceDirectSignal.Bad.frame }
                candidates += 1
                try pc.addRemoteCandidate(candidate: signal.payload, sdpMid: signal.mid)
            } else {
                guard !remoteDescription, signal.kind == (requester ? "answer" : "offer") else { return }
                remoteDescription = true
                try pc.setRemoteDescription(sdp: signal.payload, type: signal.kind)
            }
        } catch { await fail() }
    }

    private func signal(_ kind: String, _ payload: String, _ mid: String?) async throws {
        let sig = try identity.sign(data: bytes(identity.deviceId, kind, payload, mid))
        let frame = SpaceDirectSignal(transferId: grant.transferId, grantId: grant.grantId,
            kind: kind, payload: payload, mid: mid, signatureB64: sig)
        _ = try frame.encode()
        await emit(.signal(frame))
    }

    private func handle(_ event: P2PTransportEvent) async {
        guard !closed, let pc = transport else { return }
        do {
            switch event {
            case let .localDescription(sdp, type): try await signal(type, sdp, nil)
            case let .localCandidate(candidate, mid): try await signal("ice", candidate, mid)
            case .dataChannelOpen:
                try pc.send(JSONEncoder().encode(["challenge", challenge]))
            case .dataChannelMessage(let data):
                if ready {
                    let frame = try SpaceFileWire.parse(data)
                    guard live else { throw SpaceDirectSignal.Bad.frame }
                    if requester {
                        guard outstanding else { throw SpaceDirectSignal.Bad.frame }
                        outstanding = false
                        await emit(.response(frame))
                    } else {
                        guard let source else { throw SpaceDirectSignal.Bad.frame }
                        let response = try await source.response(frame)
                        guard live else { throw SpaceDirectSignal.Bad.frame }
                        // Avoid escaping "/" in base64, including an all-0xff chunk.
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.withoutEscapingSlashes]
                        let bytes = try encoder.encode(response)
                        guard bytes.count <= 20 * 1024,
                              pc.negotiatedMaxMessageSize <= 0 || bytes.count <= pc.negotiatedMaxMessageSize,
                              pc.bufferedAmount <= 256 * 1024 else { throw SpaceDirectSignal.Bad.frame }
                        try pc.send(bytes)
                    }
                    return
                }
                guard data.count <= 512 else { throw SpaceDirectSignal.Bad.frame }
                let parts = try JSONDecoder().decode([String].self, from: data)
                guard parts.count == 2 else { throw SpaceDirectSignal.Bad.frame }
                if parts[0] == "challenge", remoteChallenge == nil, UUID(uuidString: parts[1]) != nil {
                    remoteChallenge = parts[1]
                    let proof = try identity.sign(data: bytes(identity.deviceId, "proof", parts[1], challenge))
                    try pc.send(JSONEncoder().encode(["proof", proof]))
                } else if parts[0] == "proof", let remoteChallenge {
                    try SharedSpaceCrypto.verifySignature(message: bytes(peer, "proof", challenge, remoteChallenge),
                        signatureB64: parts[1], publicKeyB64: peerKey)
                    timer?.cancel()
                    ready = true
                    await emit(.ready)
                } else { throw SpaceDirectSignal.Bad.frame }
            case .dataChannelClosed, .error, .connectionStateChanged(.failed), .connectionStateChanged(.closed): await fail()
            default: break
            }
        } catch { await fail() }
    }

    private var live: Bool {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return ready && !closed && now >= grant.issuedAtMs && now < grant.expiresAtMs
    }

    func serve(_ binding: SpaceLocalFileBinding?) async {
        guard live, !requester, source == nil, let binding, binding.readable,
              binding.spaceId == grant.spaceId, binding.itemId == grant.itemId,
              binding.verifiedContentVersion == grant.contentVersion else { return }
        source = try? SpaceDirectSource(binding)
    }

    func pull(_ offset: UInt64) async {
        guard live, requester, !outstanding, let transport else { await fail(); return }
        outstanding = true
        do { try transport.send(JSONEncoder().encode(["get", String(offset)])) }
        catch { await fail() }
    }

    private func fail() async {
        guard !closed else { return }
        close()
        await emit(.failed)
    }

    #if DEBUG
    func interruptTransportForTesting() { transport?.close() }
    #endif

    func close() {
        closed = true
        source = nil
        timer?.cancel()
        pump?.cancel()
        transport?.close()
        transport = nil
    }
}

enum SpaceFileDownloadEvent: Sendable {
    case progress(UInt64, UInt64)
    case completed(String)
    case failed
    case interrupted
}

/// The authenticated direct channel is ordered. Each response must consume exactly
/// one outstanding pull. Decimal strings preserve offsets on JavaScript peers.
private enum SpaceFileWire {
    static let chunk = 12_288
    static func parse(_ data: Data) throws -> [String] {
        guard data.count <= 20 * 1024 else { throw SpaceDirectSignal.Bad.frame }
        let frame = try JSONDecoder().decode([String].self, from: data)
        guard frame.count >= 2, let offset = UInt64(frame[1]), String(offset) == frame[1] else {
            throw SpaceDirectSignal.Bad.frame
        }
        return frame
    }
}

/// Actor-confined to the receiving room. The private checkpoint's name binds
/// the partial to the exact publication. Its length is the next pull offset.
/// The entire file (including any resumed prefix) must pass SHA-256 before publish.
final class SpaceFileDownload {
    let destination: URL
    let partial: URL
    let total: UInt64
    private let expectedSHA: String?
    private let report: @Sendable (SpaceFileDownloadEvent) -> Void
    private var writer: FileHandle?
    private(set) var offset: UInt64 = 0
    private var verification: Task<String, Error>?

    static func partialURL(destination: URL, spaceId: String, itemId: String, contentVersion: String) -> URL {
        let scope = [destination.lastPathComponent, spaceId, itemId, contentVersion]
        let digest = SHA256.hash(data: Data(scope.joined(separator: "\0").utf8))
        return destination.deletingLastPathComponent()
            .appendingPathComponent(".dd-" + P2PCrypto.bytesToHex(Data(digest)) + ".downdone-part")
    }

    static func discard(destination: URL, spaceId: String, itemId: String, contentVersion: String) {
        let url = partialURL(destination: destination, spaceId: spaceId, itemId: itemId, contentVersion: contentVersion)
        let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        if validPart(fd, url) { Darwin.unlink(url.path) }
    }

    private static func validPart(_ fd: Int32, _ url: URL) -> Bool {
        var held = Darwin.stat(), path = Darwin.stat()
        return Darwin.fstat(fd, &held) == 0 && Darwin.lstat(url.path, &path) == 0 &&
            held.st_dev == path.st_dev && held.st_ino == path.st_ino &&
            held.st_mode & S_IFMT == S_IFREG && held.st_uid == geteuid() &&
            held.st_nlink == 1 && held.st_mode & 0o077 == 0
    }

    init(destination: URL, spaceId: String, itemId: String, version: String, total: UInt64,
         expectedSHA: String?, report: @escaping @Sendable (SpaceFileDownloadEvent) -> Void) throws {
        guard destination.isFileURL, !FileManager.default.fileExists(atPath: destination.path) else {
            throw SharedSpaceTransferError.unsafeDestinationPath
        }
        self.destination = destination
        self.total = total
        self.expectedSHA = expectedSHA?.lowercased()
        self.report = report
        partial = Self.partialURL(destination: destination, spaceId: spaceId, itemId: itemId, contentVersion: version)
        let fd = Darwin.open(partial.path, O_RDWR | O_CREAT | O_EXLOCK | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw SharedSpaceTransferError.concurrentWriterBlocked }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard Self.validPart(fd, partial) else { throw SharedSpaceTransferError.unsafeDestinationPath }
        offset = try file.seekToEnd()
        guard offset <= total else { throw SharedSpaceTransferError.cleanRestartRequired }
        writer = file
    }

    func firstPull() -> UInt64 {
        report(.progress(offset, total))
        return offset
    }

    func accept(_ frame: [String]) throws -> Task<String, Error>? {
        guard frame.count == 3, frame[1] == String(offset), let writer,
              Self.validPart(writer.fileDescriptor, partial) else { throw SpaceDirectSignal.Bad.frame }
        if offset < total {
            guard frame[0] == "data", let bytes = Data(base64Encoded: frame[2]),
                  bytes.count == min(UInt64(SpaceFileWire.chunk), total - offset)
            else { throw SpaceDirectSignal.Bad.frame }
            try writer.write(contentsOf: bytes)
            offset += UInt64(bytes.count)
            report(.progress(offset, total))
            return nil
        }
        guard frame[0] == "end", frame[2].utf8.count == 64 else { throw SpaceDirectSignal.Bad.frame }
        try writer.synchronize()
        let fd = Darwin.open(partial.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw SpaceDirectSignal.Bad.frame }
        guard Self.validPart(fd, partial) else {
            Darwin.close(fd)
            throw SharedSpaceTransferError.unsafeDestinationPath
        }
        verification?.cancel()
        let job = Task.detached(priority: .utility) { [total, expectedSHA] in
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            try input.seek(toOffset: 0)
            var hash = SHA256(), count: UInt64 = 0
            while let data = try input.read(upToCount: 262_144), !data.isEmpty {
                try Task.checkCancellation()
                count += UInt64(data.count)
                hash.update(data: data)
            }
            let digest = P2PCrypto.bytesToHex(Data(hash.finalize()))
            guard count == total, digest == frame[2], expectedSHA == nil || digest == expectedSHA else {
                throw SharedSpaceTransferError.sha256Mismatch(expected: frame[2], actual: digest)
            }
            return digest
        }
        verification = job
        return job
    }

    func publish(_ digest: String) throws {
        guard let writer, Self.validPart(writer.fileDescriptor, partial),
              try writer.seekToEnd() == total,
              Darwin.renamex_np(partial.path, destination.path, UInt32(RENAME_EXCL)) == 0
        else { throw SharedSpaceTransferError.unsafeDestinationPath }
        try? writer.close()
        self.writer = nil
        report(.completed(digest))
    }

    func stop(discard: Bool, failed: Bool = false) {
        verification?.cancel()
        guard let writer else { return }
        if discard && Self.validPart(writer.fileDescriptor, partial) { Darwin.unlink(partial.path) }
        try? writer.close()
        self.writer = nil
        report(failed ? .failed : .interrupted)
    }
}

/// One open regular file per authorized owner endpoint. Changes of path, inode,
/// size or timestamps close the channel before another payload can be sent.
private actor SpaceDirectSource {
    let original: SpaceLocalFileBinding
    private let file: FileHandle
    private let opened: Darwin.stat
    private var nextOffset: UInt64?
    private var digest: String?

    init(_ binding: SpaceLocalFileBinding) throws {
        original = binding
        let fd = Darwin.open(binding.localPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw SharedSpaceTransferError.modifiedDuringRead }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = Darwin.stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, UInt64(info.st_size) == binding.expectedSizeBytes,
              Int64((Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9) * 1000) == binding.expectedModifiedAtMs
        else { throw SharedSpaceTransferError.modifiedDuringRead }
        opened = info
    }

    func response(_ frame: [String]) throws -> [String] {
        guard frame.count == 2, frame[0] == "get", let offset = UInt64(frame[1]),
              offset <= original.expectedSizeBytes, nextOffset == nil || nextOffset == offset
        else { throw SpaceDirectSignal.Bad.frame }
        try check()
        if digest == nil {
            var hash = SHA256()
            while let data = try file.read(upToCount: 262_144), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            let value = P2PCrypto.bytesToHex(Data(hash.finalize()))
            if let expected = original.verifiedSha256Hex, expected.lowercased() != value {
                throw SharedSpaceTransferError.modifiedDuringRead
            }
            digest = value
            try file.seek(toOffset: offset)
            try check()
        }
        if offset == original.expectedSizeBytes, let digest {
            nextOffset = .max
            return ["end", frame[1], digest]
        }
        let count = Int(min(UInt64(SpaceFileWire.chunk), original.expectedSizeBytes - offset))
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw SharedSpaceTransferError.modifiedDuringRead
        }
        try check()
        nextOffset = offset + UInt64(count)
        return ["data", frame[1], data.base64EncodedString()]
    }

    private func check() throws {
        var current = Darwin.stat()
        guard Darwin.lstat(original.localPath, &current) == 0, current.st_dev == opened.st_dev,
              current.st_ino == opened.st_ino, current.st_size == opened.st_size,
              current.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec
        else { throw SharedSpaceTransferError.modifiedDuringRead }
    }
}
