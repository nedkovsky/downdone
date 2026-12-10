import CryptoKit
import Darwin
import Foundation
import Network

/// Autonomous DownDone-LAN-v1 checks using ephemeral fixtures and IPv4 loopback.
@main
struct Verify11LAN {
    static func main() async {
        let watchdog = DispatchWorkItem {
            FileHandle.standardError.write(Data("FAIL: LAN verification timed out\n".utf8))
            _exit(1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: watchdog)
        defer { watchdog.cancel() }

        let checks: [(String, () async throws -> Void)] = [
            ("LAN subnet and interface selection", verifyLANRouting),
            ("framing round trip and strict size limits", verifyFraming),
            ("batched encrypted frames remain independently readable over TCP", verifyBatchedFrames),
            ("incomplete and oversized frames over TCP", verifyBadTCPFrames),
            ("deterministic P-256 handshake, SAS, AEAD tamper and replay rejection", verifyCrypto),
            ("single-file receipt, SHA-256 and no replacement over TCP", verifySingleFile),
            ("nested folder, hidden file and empty directory received over TCP", verifyFolder),
            ("many small files are pipelined without losing acknowledgements", verifyManySmallFiles),
            ("interrupted transfer resumes from completed files on either side", verifyResume),
            ("loopback throughput is not capped by the LAN stack", verifyLoopbackThroughput),
            ("empty selected folder is delivered over TCP", verifyEmptyFolder),
            ("recipient refusal before data or staging", verifyDeclined),
            ("sender refusal when the displayed SAS does not match", verifyMismatchedCode),
            ("unsafe paths and source symlink escape are rejected", verifyPaths),
            ("wrong content hash is refused before publication", verifyBadFileHash),
            ("disk space check runs before ACCEPT", verifyInsufficientSpace),
            ("in-flight source mutation aborts without publishing", verifySourceMutation),
            ("a source parent replaced by a symlink is rejected", verifyReplacedSourceParent),
            ("receiver cancellation cleans private staging", verifyCancellation),
            ("sender socket loss cleans private staging", verifyDisconnect),
            ("LAN receive queue progress, cancellation and persisted delivered path", verifyDownloadQueue),
            ("LAN notes limits, persistence, tombstones and encrypted TCP sync", verifyLANNotes),
        ]
        var failures = 0
        for (name, run) in checks {
            do {
                try await run()
                print("PASS: \(name)")
            } catch {
                failures += 1
                print("FAIL: \(name): \(error)")
            }
        }
        print("\(checks.count - failures)/\(checks.count) LAN checks passed")
        if failures > 0 { exit(1) }
    }

    private static func verifyLANRouting() throws {
        func bytes(_ address: String) -> Data {
            if let v4 = IPv4Address(address) { return v4.rawValue }
            return IPv6Address(address)!.rawValue
        }
        func matches(_ local: String, _ remote: String, _ mask: String) -> Bool {
            LANShareManager.sameLANSubnet(local: bytes(local), remote: bytes(remote), mask: bytes(mask))
        }
        try expect(matches("192.168.1.2", "192.168.1.3", "255.255.255.0"), "Private subnet rejected")
        try expect(!matches("192.168.1.2", "192.168.2.3", "255.255.255.0"), "Different subnet accepted")
        try expect(!matches("8.8.8.8", "8.8.8.9", "255.255.255.0"), "Public subnet accepted")
        try expect(matches("169.254.1.2", "169.254.4.5", "255.255.255.255"), "IPv4 link-local rejected")
        try expect(matches("fe80::1", "fe80::2", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), "IPv6 link-local rejected")
        try expect(!matches("fe80::1", "2001:4860::1", "::"), "Public IPv6 accepted")
        let mapped = NWEndpoint.hostPort(host: .ipv6(IPv6Address("::ffff:192.168.1.2")!), port: 1)
        try expect(LANShareManager.sourceAddress(mapped) == bytes("192.168.1.2"), "Mapped IPv4 was not unwrapped")
        try expect(LANShareManager.interfaceRank(name: "en1", type: .wiredEthernet) > LANShareManager.interfaceRank(name: "en0", type: .wifi), "Wired interface not preferred")
        try expect(LANShareManager.interfaceRank(name: "en0", type: .wifi) > LANShareManager.interfaceRank(name: "bridge0", type: .wiredEthernet), "Bridge preferred over Wi-Fi")
        try expect(LANShareManager.interfaceRank(name: "utun0", type: .other) < LANShareManager.interfaceRank(name: "en2", type: .other), "Tunnel preferred over local interface")
        var shortMask = sockaddr()
        shortMask.sa_len = 2
        let mask = withUnsafePointer(to: &shortMask) { LANShareManager.ipBytes($0, family: AF_INET6) }
        try expect(mask == Data(repeating: 0, count: 16), "Short netmask was not zero-padded")
    }

    private static func verifyFraming() throws {
        let payload = Data([0x11, 0x22, 0x00, 0xff])
        let frame = try LANFrame.encode(payload)
        try expect(frame == Data([0, 0, 0, 4]) + payload, "Unexpected wire frame")
        try expect(try LANFrame.payloadLength(Data(frame.prefix(4))) == 4, "Unexpected payload length")
        try expect(try LANFrame.decode(frame) == payload, "Payload changed in round trip")

        let maxSize = 1_048_576
        let maxPayload = Data(repeating: 0x25, count: maxSize)
        try expect(try LANFrame.decode(LANFrame.encode(maxPayload)) == maxPayload, "Maximum frame rejected")
        try expectRejected("Oversized payload can be encoded") { try LANFrame.encode(maxPayload + Data([0])) }
        try expectRejected("Zero-length header is accepted") { try LANFrame.payloadLength(Data(repeating: 0, count: 4)) }
        try expectRejected("Oversized header is accepted") { try LANFrame.payloadLength(Data([0, 0x10, 0, 1])) }
        try expectRejected("Partial header is accepted") { try LANFrame.payloadLength(Data([0, 0, 1])) }
        try expectRejected("Incomplete frame is accepted") { try LANFrame.decode(Data(frame.dropLast())) }
        try expectRejected("Extra bytes are accepted by the single-frame codec") { try LANFrame.decode(frame + Data([0])) }
    }

    private static func verifyBadTCPFrames() async throws {
        for wire in [Data([0xff, 0xff, 0xff, 0xff]), Data([0, 0, 0, 4, 0x10])] {
            let fixture = try LoopbackListener()
            defer { fixture.listener.cancel() }
            let sender = try await fixture.makeClient()
            sender.start(queue: DispatchQueue(label: "Verify11LAN.raw-client"))
            defer { sender.cancel() }
            let receiver = LANConnection(try await fixture.acceptClient())
            defer { receiver.close() }

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sender.send(content: wire, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed {
                    if let error = $0 { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
            let result = await outcome { try await receiver.receive() }
            _ = try failure(result, "Malformed or incomplete TCP frame reached the protocol")
        }
    }

    private static func verifyBatchedFrames() async throws {
        try await withLoopback { sender, receiver in
            async let senderChannel = LANChannel.open(sender, role: .sender)
            async let receiverChannel = LANChannel.open(receiver, role: .receiver)
            let (outbound, inbound) = try await (senderChannel, receiverChannel)
            let frames = (0..<4).map { Data(repeating: UInt8($0), count: 256 * 1024) }
            async let sending: Void = outbound.sendBatch(frames)
            for expected in frames {
                let received = try await inbound.receive()
                try expect(received == expected, "Batched frame changed or arrived out of order")
            }
            try await sending
        }
    }

    private static func verifyCrypto() throws {
        func handshake(_ role: P2PRole, scalar: UInt8, nonce: UInt8) throws -> LANHandshake {
            let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([scalar]))
            return try LANHandshake(role: role, privateKey: key, nonce: Data(repeating: nonce, count: 32))
        }

        let sender = try handshake(.sender, scalar: 1, nonce: 0x11)
        let receiver = try handshake(.receiver, scalar: 2, nonce: 0x22)
        let substituteForReceiver = try handshake(.receiver, scalar: 3, nonce: 0x33)
        let substituteForSender = try handshake(.sender, scalar: 4, nonce: 0x44)

        try expect(P2PCrypto.bytesToHex(sender.commitment) == "4b9365b98446f54c4c4ea51da6fde36de9b75ea548cca39851b25c68fbca9db0", "Sender commitment differs from the reference SHA-256 vector")
        try expect(P2PCrypto.bytesToHex(receiver.commitment) == "f9bf8b447a8bbd9bcb5b7718d9361d19a65ae16648c555680b61323279ea2e30", "Receiver commitment differs from the reference SHA-256 vector")
        let a = try sender.establish(peerCommitment: receiver.commitment, peerReveal: receiver.reveal)
        let b = try receiver.establish(peerCommitment: sender.commitment, peerReveal: sender.reveal)
        try expect(a.code == b.code, "The two legitimate SAS codes differ")
        try expect(a.code == "528373", "SAS differs from the reference ECDH/HKDF transcript vector")
        try expectRejected("A replacement public key passed the original commitment") {
            try sender.establish(peerCommitment: receiver.commitment, peerReveal: substituteForReceiver.reveal)
        }
        let splitA = try sender.establish(peerCommitment: substituteForReceiver.commitment, peerReveal: substituteForReceiver.reveal)
        let splitB = try receiver.establish(peerCommitment: substituteForSender.commitment, peerReveal: substituteForSender.reveal)
        try expect(splitA.code != splitB.code, "Distinct fixed-key MITM transcripts produced the same SAS")

        let data = Data("authenticated payload".utf8)
        let fromSender = try a.encrypt(data)
        let nextFromSender = try a.encrypt(data)
        let fromReceiver = try b.encrypt(data)
        try expect(fromSender != fromReceiver, "Opposite directions emitted the same ciphertext")
        try expect(
            P2PCrypto.bytesToHex(fromSender) ==
                "1001000000000000000000000006d4c12b0dcaaef9db137575d42fd7558533840610572211010223acbda271f5d5e874d928",
            "Sender ciphertext differs from the OpenSSL reference"
        )
        try expect(
            P2PCrypto.bytesToHex(fromReceiver) ==
                "10020000000000000000000000cce5f280dc5efa5a319b29001c14a3ea6bd952589afdd91a976bcceadfe21a58bac272d056",
            "Receiver ciphertext differs from the OpenSSL reference"
        )
        try expectRejected("Out-of-order sequence was accepted") { try b.decrypt(nextFromSender) }
        var badTag = fromSender
        badTag[badTag.index(before: badTag.endIndex)] ^= 0x01
        try expectRejected("A modified authentication tag was accepted") { try b.decrypt(badTag) }
        try expect(try b.decrypt(fromSender) == data, "Authentication failure consumed a receive sequence")
        try expect(try a.decrypt(fromReceiver) == data, "Reverse-direction decryption failed")
        try expectRejected("A replay was accepted") { try b.decrypt(fromSender) }
        try expect(try b.decrypt(nextFromSender) == data, "Out-of-order packet or replay consumed a receive sequence")
        try expectRejected("MITM session accepted original ciphertext") { try splitA.decrypt(fromReceiver) }
    }

    private static func verifySingleFile() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let source = try fixture.writeSource("report.bin", data: sampleBytes(count: 900_137))
        let original = Data("original destination data".utf8)
        try original.write(to: fixture.destination.appendingPathComponent("report.bin"))
        let link = fixture.destination.appendingPathComponent("report (2).bin")
        let missingTarget = fixture.root.appendingPathComponent("does-not-exist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missingTarget)

        let prepared = try prepare([source])
        let codes = CodeObservations()
        let result = try await exchange(prepared, confirm: { code in
            await codes.recordSender(code)
            return true
        }) { offer, code in
            try expect(offer.senderID == identity.id && offer.senderName == identity.name && offer.os == identity.os, "Offer identity changed")
            try expect(offer.shareName == "report.bin" && offer.fileCount == 1, "Wrong offer filename or count")
            try expect(offer.totalBytes == 900_137 && offer.preview == ["report.bin"], "Wrong offer size or preview")
            try expect(try children(fixture.destination) == ["report (2).bin", "report.bin"], "Destination changed before consent")
            await codes.recordReceiver(code)
            return fixture.destination
        }
        try result.sender.get()
        let final = try result.receiver.get()
        try expect(try digest(final) == digest(source), "Received file SHA-256 mismatch")
        try expect(try Data(contentsOf: fixture.destination.appendingPathComponent("report.bin")) == original, "Existing file was overwritten")
        try expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == missingTarget.path, "Existing dangling symlink was overwritten")
        try expect(!FileManager.default.fileExists(atPath: missingTarget.path), "Data escaped through the dangling symlink")
        try expect(final.lastPathComponent != "report.bin" && final.lastPathComponent != link.lastPathComponent, "Collision did not choose another name")
        try expect(try children(fixture.destination) == ["report (2).bin", "report.bin", final.lastPathComponent], "Staging remains after success")
        let codePair = await codes.values()
        try expect(codePair.0 != nil && codePair.0 == codePair.1, "The two consent callbacks received different SAS codes")
    }

    private static func verifyFolder() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let ordinary = try fixture.writeSource("bundle/photos/one/frame.dat", data: sampleBytes(count: 800_095))
        let empty = try fixture.writeSource("bundle/photos/one/empty.txt", data: Data())
        let sibling = try fixture.writeSource("bundle/photos/notes.txt", data: Data("folder data".utf8))
        let hidden = try fixture.writeSource("bundle/photos/.hidden", data: Data("included hidden file".utf8))
        try FileManager.default.createDirectory(
            at: fixture.source.appendingPathComponent("bundle/photos/empty/nested", isDirectory: true),
            withIntermediateDirectories: true
        )
        let existingFolder = fixture.destination.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: existingFolder, withIntermediateDirectories: true)
        let sentinel = existingFolder.appendingPathComponent("untouched.txt")
        let sentinelData = Data("pre-existing folder".utf8)
        try sentinelData.write(to: sentinel)

        let prepared = try prepare([fixture.source.appendingPathComponent("bundle", isDirectory: true)])
        let result = try await exchange(prepared) { offer, _ in
            try expect(offer.fileCount == 4 && offer.directoryCount == 4 && offer.shareName == "bundle", "Wrong nested folder offer")
            return fixture.destination
        }
        try result.sender.get()
        let final = try result.receiver.get()
        try expect(final.lastPathComponent != existingFolder.lastPathComponent, "Existing folder was reused")
        try expect(try Data(contentsOf: sentinel) == sentinelData, "Existing folder content changed")
        try expect(try children(existingFolder) == ["untouched.txt"], "Transfer merged into an existing folder")
        for (source, relative) in [
            (ordinary, "photos/one/frame.dat"), (empty, "photos/one/empty.txt"),
            (sibling, "photos/notes.txt"), (hidden, "photos/.hidden")
        ] {
            let delivered = final.appendingPathComponent(relative)
            try expect(try digest(delivered) == digest(source), "SHA-256 mismatch for \(relative)")
        }
        try expect(try children(final.appendingPathComponent("photos/empty/nested")).isEmpty,
                   "Empty nested directory not preserved")
        try expect(try children(fixture.destination) == ["bundle", final.lastPathComponent], "Staging remains after nested publication")
    }

    private static func verifyManySmallFiles() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        var expected: [(String, URL)] = []
        for index in 0..<200 {
            let relative = "dir\(index % 7)/file-\(index).bin"
            let size = 128 + (index * 7_919) % 12_288
            let url = try fixture.writeSource("many/\(relative)", data: sampleBytes(count: size))
            expected.append((relative, url))
        }
        let folder = fixture.source.appendingPathComponent("many", isDirectory: true)
        let prepared = try prepare([folder])
        let fileCount = expected.count
        let result = try await exchange(prepared) { offer, _ in
            try expect(offer.fileCount == fileCount, "Wrong many-files offer")
            return fixture.destination
        }
        // With pipelined file acknowledgements the receiver must keep draining
        // acks while data is still being written.
        try result.sender.get()
        let final = try result.receiver.get()
        for (relative, source) in expected {
            try expect(try digest(final.appendingPathComponent(relative)) == digest(source),
                       "SHA-256 mismatch for \(relative)")
        }
        try expect(try children(fixture.destination) == ["many"], "Staging remains after many-file transfer")
    }

    private static func verifyResume() async throws {
        func makeState(_ fixture: FileFixture, prepared: P2PPreparedShare,
                       transferID: String, completedCount: Int) throws -> LANReceiverResumeState {
            let staging = try LANStaging(destination: fixture.destination,
                                         totalBytes: prepared.manifest.totalSize)
            for entry in prepared.manifest.files.prefix(completedCount) {
                guard let snapshot = prepared.filesById[entry.id] else { throw TestFailure("missing snapshot") }
                let fd = try staging.createFile(entry)
                try LANStaging.write(Data(contentsOf: snapshot.localURL), to: fd)
                close(fd)
            }
            let partial = prepared.manifest.files[completedCount]
            let partialFD = try staging.createFile(partial)
            try LANStaging.write(Data([0xAB, 0xCD]), to: partialFD)
            close(partialFD)
            let bytes = prepared.manifest.files.prefix(completedCount).reduce(UInt64(0)) { $0 + $1.size }
            return LANReceiverResumeState(
                transferID: transferID,
                manifestHash: LANTransfer.manifestHash(prepared.manifest),
                peerID: identity.id,
                senderID: identity.id,
                manifest: prepared.manifest,
                directories: prepared.directories,
                staging: staging,
                destination: fixture.destination,
                completedCount: completedCount,
                completedBytes: bytes
            )
        }

        func makePrepared(_ fixture: FileFixture) throws -> P2PPreparedShare {
            for index in 0..<3 {
                _ = try fixture.writeSource("resume/file-\(index).bin",
                                            data: sampleBytes(count: 180_000 + index * 1_000))
            }
            return try prepare([fixture.source.appendingPathComponent("resume", isDirectory: true)])
        }

        // Sender-initiated resume.
        do {
            let fixture = try FileFixture()
            defer { fixture.clean() }
            let prepared = try makePrepared(fixture)
            let transferID = UUID().uuidString
            let state = try makeState(fixture, prepared: prepared, transferID: transferID, completedCount: 1)
            let senderState = LANSenderResumeState(
                transferID: transferID,
                manifestHash: LANTransfer.manifestHash(prepared.manifest),
                peerID: identity.id, prepared: prepared, identity: identity
            )
            let (sent, received) = try await withLoopback { sender, receiver in
                async let sentResult = outcome {
                    try await LANTransfer.resumeSend(over: sender, state: senderState, progress: { _, _ in })
                }
                async let receivedResult = outcome {
                    try await LANTransfer.receiveIncoming(
                        over: receiver,
                        approval: { _, _ in nil },
                        progress: { _, _ in },
                        onNotesSync: { _ in throw TestFailure("unexpected notes") },
                        resume: { _ in LANResumeSession(role: .receive(state), progress: { _, _ in }) }
                    )
                }
                return await (sentResult, receivedResult)
            }
            try sent.get()
            guard case .file(let url) = try received.get() else { throw TestFailure("resume did not deliver") }
            for file in prepared.manifest.files {
                let delivered = url.appendingPathComponent(file.relPath)
                let source = prepared.filesById[file.id]!.localURL
                try expect(try digest(delivered) == digest(source), "resumed file mismatch: \(file.relPath)")
            }
        }

        // Receiver-initiated resume.
        do {
            let fixture = try FileFixture()
            defer { fixture.clean() }
            let prepared = try makePrepared(fixture)
            let transferID = UUID().uuidString
            let state = try makeState(fixture, prepared: prepared, transferID: transferID, completedCount: 1)
            let senderState = LANSenderResumeState(
                transferID: transferID,
                manifestHash: LANTransfer.manifestHash(prepared.manifest),
                peerID: identity.id, prepared: prepared, identity: identity
            )
            let (received, sent) = try await withLoopback { receiver, sender in
                async let receivedResult = outcome {
                    try await LANTransfer.resumeReceive(over: receiver, state: state, progress: { _, _ in })
                }
                async let sentResult = outcome {
                    try await LANTransfer.receiveIncoming(
                        over: sender,
                        approval: { _, _ in nil },
                        progress: { _, _ in },
                        onNotesSync: { _ in throw TestFailure("unexpected notes") },
                        resume: { _ in LANResumeSession(role: .send(senderState), progress: { _, _ in }) }
                    )
                }
                return await (receivedResult, sentResult)
            }
            let url = try received.get()
            guard case .sent = try sent.get() else { throw TestFailure("sender did not report sent") }
            for file in prepared.manifest.files {
                let delivered = url.appendingPathComponent(file.relPath)
                let source = prepared.filesById[file.id]!.localURL
                try expect(try digest(delivered) == digest(source), "reverse resumed file mismatch: \(file.relPath)")
            }
        }
    }

    private static func verifyLoopbackThroughput() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let bytes = 64 * 1024 * 1024
        _ = try fixture.writeSource("throughput.bin", data: Data(repeating: 0x5A, count: bytes))
        let file = fixture.source.appendingPathComponent("throughput.bin")
        let prepared = try prepare([file])
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await exchange(prepared) { _, _ in fixture.destination }
        let elapsed = start.duration(to: clock.now)
        try result.sender.get()
        try result.receiver.get()
        let components = elapsed.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let mib = Double(bytes) / (1024 * 1024) / max(seconds, 0.001)
        print(String(format: "Loopback throughput: %.1f MiB/s", mib))
        try expect(mib > 10, "Loopback LAN throughput is unexpectedly low: \(mib) MiB/s")
    }

    private static func verifyEmptyFolder() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let folder = fixture.source.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = try await exchange(prepare([folder])) { offer, _ in
            try expect(offer.fileCount == 0 && offer.totalBytes == 0 && offer.isMultiFile, "Wrong empty folder offer")
            return fixture.destination
        }
        try result.sender.get()
        let final = try result.receiver.get()
        try expect(final.lastPathComponent == "empty", "Empty folder missing")
        try expect(try children(final).isEmpty, "Empty folder contains unexpected files")
        try expect(try children(fixture.destination) == ["empty"], "Staging remains after empty folder transfer")
    }

    private static func verifyDeclined() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let prepared = try fixture.prepareLargeFile().prepared
        let sent = ByteObservations()
        let received = ByteObservations()
        let offerObserved = ByteObservations()
        let result = try await exchange(prepared, senderProgress: { bytes, _ in await sent.record(bytes) }, receiverProgress: { bytes, _ in await received.record(bytes) }) { offer, _ in
            try expect(try children(fixture.destination).isEmpty, "Destination was touched before user consent")
            await offerObserved.record(offer.totalBytes)
            return nil
        }
        let receiverError = try failure(result.receiver, "Receiver finished a rejected transfer")
        guard case LANError.declined = receiverError else { throw TestFailure("Wrong receiver refusal: \(receiverError)") }
        _ = try failure(result.sender, "Sender finished a rejected transfer")
        let bytesSent = await sent.maximum
        let bytesReceived = await received.maximum
        let advertisedBytes = await offerObserved.maximum
        try expect(advertisedBytes > 0 && bytesSent == 0 && bytesReceived == 0, "Rejected offer transferred file bytes")
        try expect(try children(fixture.destination).isEmpty, "Refusal left a partial file or staging directory")
    }

    private static func verifyMismatchedCode() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let prepared = try fixture.prepareLargeFile().prepared
        let sent = ByteObservations()
        let started = ContinuousClock.now
        let result = try await exchange(prepared, confirm: { _ in false }, senderProgress: { bytes, _ in await sent.record(bytes) }) { _, _ in
            fixture.destination
        }
        let senderError = try failure(result.sender, "Sender did not abort after refusing the SAS")
        guard case LANError.codeMismatch = senderError else { throw TestFailure("Wrong SAS refusal: \(senderError)") }
        try expect(started.duration(to: .now) < .seconds(10), "SAS refusal waited for the receiver's offer timeout")
        _ = try failure(result.receiver, "Receiver published data after sender refused the SAS")
        let bytesSent = await sent.maximum
        try expect(bytesSent == 0, "Sender transferred bytes before confirming the SAS")
        try expect(try children(fixture.destination).isEmpty, "SAS refusal left a partial file or staging directory")
    }

    private static func verifyPaths() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let folder = fixture.source.appendingPathComponent("with-link", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = fixture.root.appendingPathComponent("outside.txt")
        let outsideBytes = Data("outside share root".utf8)
        try outsideBytes.write(to: outside)
        let link = folder.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try expectRejected("External symlink inside share root was accepted") { try prepare([folder]) }
        try expectRejected("Selected symlink was accepted") { try prepare([link]) }
        try FileManager.default.removeItem(at: link)
        let internalFile = try fixture.writeSource("with-link/inside.txt", data: Data("internal".utf8))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: internalFile)
        try expectRejected("Internal symlink inside share root was accepted by LAN policy") { try prepare([folder]) }

        let visible = (0..<8).map { P2PFileEntry(id: UInt32($0), relPath: "safe-\($0).txt", size: 0) }
        // The preview remains legitimate. The ninth entry reaches the receiver only in the accepted manifest.
        for unsafe in ["../outside.txt", "/\u{0301}absolute.txt", "nested/CON.txt",
                       "nested/CON.\u{0301}txt", "nested/stream:ads.txt"] {
            let result = try await receiveFromManualSender(in: fixture.destination) { channel in
                try await sendOffer(channel, totalBytes: 0, paths: visible.map(\.relPath) + [unsafe], isMultiFile: true)
                try await channel.expect(LANMessage.accept)
                let entries = visible + [P2PFileEntry(id: 8, relPath: unsafe, size: 0)]
                try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.manifestBatch, payload: entries))
                try await expectClosed(channel, "Receiver replied to the unsafe manifest")
            }
            try result.sender.get()
            let error = try failure(result.receiver, "Receiver published an unsafe manifest")
            guard case P2PShareError.pathRejected = error else { throw TestFailure("Wrong path rejection for \(unsafe): \(error)") }
        }
        try expect(try Data(contentsOf: outside) == outsideBytes, "Traversal modified a file outside the destination")
        try expect(try children(fixture.destination).isEmpty, "Unsafe paths left destination artifacts")
    }

    private static func verifyBadFileHash() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let data = Data("This file must not be published".utf8)
        let result = try await receiveFromManualSender(in: fixture.destination) { channel in
            try await sendOffer(channel, totalBytes: UInt64(data.count), paths: ["bad-hash.txt"])
            try await channel.expect(LANMessage.accept)
            let entry = P2PFileEntry(id: 0, relPath: "bad-hash.txt", size: UInt64(data.count))
            try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.manifestBatch, payload: [entry]))
            try await channel.send(P2PCrypto.encodeChunkInner(fileId: 0, offset: 0, payload: data))
            let invalid = P2PFileCompletePayload(fileId: 0, totalBytes: entry.size, sha256: String(repeating: "0", count: 64))
            try await channel.send(P2PCrypto.encodeJsonInner(P2PWire.innerFileComplete, payload: invalid))
            try await expectClosed(channel, "Receiver acknowledged an incorrect SHA-256")
        }
        try result.sender.get()
        let error = try failure(result.receiver, "Receiver published data with the wrong SHA-256")
        guard case LANError.protocolViolation = error else { throw TestFailure("Wrong checksum failure: \(error)") }
        try expect(try children(fixture.destination).isEmpty, "Wrong SHA-256 left a partial file or staging directory")
    }

    private static func verifyInsufficientSpace() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let result = try await receiveFromManualSender(in: fixture.destination) { channel in
            try await sendOffer(channel, totalBytes: UInt64(Int64.max), paths: ["oversized.bin"])
            try await expectClosed(channel, "Receiver accepted an offer larger than free disk space")
        }
        try result.sender.get()
        let error = try failure(result.receiver, "Receiver accepted an offer larger than free disk space")
        guard case P2PShareError.ioError = error else { throw TestFailure("Wrong free-space failure: \(error)") }
        try expect(try children(fixture.destination).isEmpty, "Disk preflight left staging artifacts")
    }

    private static func verifySourceMutation() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let (url, prepared) = try fixture.prepareLargeFile()
        let progress = ByteObservations()
        let result = try await exchange(prepared, senderProgress: { bytes, total in
            guard bytes > 0, bytes < total, await progress.recordFirstPartial(bytes) else { return }
            let changed = truncate(url.path, off_t(total + 1)) == 0
            await progress.recordAction(changed)
        }) { _, _ in fixture.destination }
        let sourceChanged = await progress.actionSucceeded
        try expect(sourceChanged, "Could not mutate the source during the first chunk")
        let error = try failure(result.sender, "Sender accepted source mutation during transfer")
        guard case P2PShareError.fileModifiedTOCTOU = error else { throw TestFailure("Wrong source mutation failure: \(error)") }
        _ = try failure(result.receiver, "Receiver published a mutated transfer")
        try expect(try children(fixture.destination).isEmpty, "Source mutation left a partial file or staging directory")
    }

    private static func verifyCancellation() async throws {
        try await verifyInterrupted(dropSocket: false)
    }

    private static func verifyReplacedSourceParent() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let source = try fixture.writeSource("parent/leaf.bin", data: sampleBytes(count: 128))
        let parent = source.deletingLastPathComponent()
        let moved = fixture.root.appendingPathComponent("moved", isDirectory: true)
        let prepared = try prepare([parent])
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)

        let result = try await exchange(prepared) { _, _ in fixture.destination }
        let error = try failure(result.sender, "Sender read through a replaced parent directory")
        switch error {
        case P2PShareError.symlinkEscape, P2PShareError.fileModifiedTOCTOU: break
        default: throw TestFailure("Wrong source parent failure: \(error)")
        }
        _ = try failure(result.receiver, "Receiver published an invalid transfer")
        try expect(try children(fixture.destination).isEmpty, "Symlink substitution left a staging directory")
    }

    private static func verifyDisconnect() async throws {
        try await verifyInterrupted(dropSocket: true)
    }

    private static func verifyInterrupted(dropSocket: Bool) async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let prepared = try fixture.prepareLargeFile().prepared
        let progress = ByteObservations()
        let (chunkGate, releaseSender) = AsyncStream<Void>.makeStream()

        let (sent, received) = try await withLoopback { sender, receiver in
            async let senderResult = outcome {
                _ = try await LANTransfer.send(over: sender, prepared: prepared, identity: identity, confirmation: { _ in true }, progress: { bytes, total in
                    guard bytes > 0, bytes < total else { return }
                    // Hold the sender after the first chunk until the receiver interrupts the session.
                    for await _ in chunkGate {}
                })
            }
            async let receiverResult = outcome {
                defer { releaseSender.finish() }
                return try await LANTransfer.receive(over: receiver, approval: { _, _ in fixture.destination }, progress: { bytes, total in
                    guard bytes > 0, bytes < total, await progress.recordFirstPartial(bytes) else { return }
                    await progress.recordAction((try? fixture.hasPrivateStaging()) == true)
                    if dropSocket {
                        sender.close()
                    } else {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    releaseSender.finish()
                })
            }
            return await (senderResult, receiverResult)
        }
        let sawStaging = await progress.actionSucceeded
        try expect(sawStaging, "Partial receive never wrote to a 0700 staging root with a 0600 file")
        let senderError = try failure(sent, "Sender completed after an interrupted receiver")
        try expect(senderError is LANError, "Sender surfaced a raw network error: \(senderError)")
        _ = try failure(received, "Receiver published after an interruption")
        try expect(try children(fixture.destination).isEmpty, "Interrupted transfer left a partial file or staging directory")
    }

    @MainActor
    private static func verifyDownloadQueue() async throws {
        let fixture = try FileFixture()
        defer { fixture.clean() }
        let history = DownloadHistoryStore(fileURL: fixture.root.appendingPathComponent("history.json"))
        let resume = P2PResumeStore(baseDirectory: fixture.root.appendingPathComponent("p2p", isDirectory: true))
        let torrents = TorrentSessionStore(root: fixture.root.appendingPathComponent("torrent", isDirectory: true))
        let manager = DownloadManager(historyStore: history, p2pEngine: P2PDownloadEngine(resumeStore: resume), torrentStore: torrents) { _ in
            throw TestFailure("A LAN job started rclone")
        }
        let id = UUID()
        let offer = LANOffer(senderID: identity.id, senderName: identity.name, os: identity.os, shareName: "report.txt",
                             fileCount: 1, totalBytes: 16, preview: ["report.txt"], isMultiFile: false)
        manager.beginLANReceive(id: id, offer: offer, directory: fixture.destination, cancel: {})
        try expect(manager.activeJobs.first?.engineID == .lanShare && manager.activeJobs.first?.status == .preparing, "Accepted LAN offer did not become an active job")

        manager.updateLANReceive(id: id, progress: DownloadEngineProgress(bytes: 8, totalBytes: 16, speed: 42))
        let active = manager.activeJobs.first
        try expect(active?.status == .downloading && active?.bytesDownloaded == 8 && active?.speed == 42, "Live LAN progress was lost")
        let delivered = fixture.destination.appendingPathComponent("report (2).txt")
        manager.finishLANReceive(id: id, result: .success(delivered))
        guard let stored = history.load().first(where: { $0.id == id }) else { throw TestFailure("LAN receipt missing from history") }
        try expect(stored.engineID == .lanShare && stored.status == .completed && stored.destinationURL == delivered && stored.name == delivered.lastPathComponent, "History lost engine or collision-resolved receipt path")
        try expect(!manager.canRedownload(stored), "Completed LAN receipt was eligible for redownload")

        let interrupted = UUID()
        var cancelCalled = false
        manager.beginLANReceive(id: interrupted, offer: offer, directory: fixture.destination) {
            cancelCalled = true
            manager.finishLANReceive(id: interrupted, result: .failure(LANError.disconnected))
        }
        await manager.cancel(jobID: interrupted)
        guard let cancelled = history.load().first(where: { $0.id == interrupted }) else { throw TestFailure("LAN cancellation missing from history") }
        try expect(cancelCalled && cancelled.status == .cancelled, "Cancelling the queue job did not stop the LAN socket job")
        try expect(!manager.canRetry(cancelled), "Cancelled LAN receipt was eligible for retry")
    }

    private typealias TransferResult = (sender: Result<Void, Error>, receiver: Result<URL, Error>)
    private typealias Progress = @Sendable (UInt64, UInt64) async -> Void
    private typealias Approval = @Sendable (LANOffer, String) async throws -> URL?

    private static let identity = LANIdentity(id: "a28a6126-c1cd-43a5-ba80-ae8bd8bbdc0b", name: "Verify11LAN Sender", os: "macos")

    private static func exchange(
        _ prepared: P2PPreparedShare,
        confirm: @escaping @Sendable (String) async throws -> Bool = { _ in true },
        senderProgress: @escaping Progress = { _, _ in },
        receiverProgress: @escaping Progress = { _, _ in },
        approval: @escaping Approval
    ) async throws -> TransferResult {
        try await withLoopback { sender, receiver in
            async let senderResult = outcome {
                _ = try await LANTransfer.send(over: sender, prepared: prepared, identity: identity, confirmation: confirm, progress: senderProgress)
            }
            async let receiverResult = outcome {
                try await LANTransfer.receive(over: receiver, approval: approval, progress: receiverProgress)
            }
            return await (senderResult, receiverResult)
        }
    }

    private static func receiveFromManualSender(
        in destination: URL, send: @escaping @Sendable (LANChannel) async throws -> Void
    ) async throws -> TransferResult {
        try await withLoopback { sender, receiver in
            async let senderResult = outcome {
                defer { sender.close() }
                try await send(LANChannel.open(sender, role: .sender))
            }
            async let receiverResult = outcome {
                try await LANTransfer.receive(over: receiver, approval: { _, _ in destination })
            }
            return await (senderResult, receiverResult)
        }
    }

    private static func sendOffer(_ channel: LANChannel, totalBytes: UInt64, paths: [String], isMultiFile: Bool = false) async throws {
        let offer = LANOffer(senderID: identity.id, senderName: identity.name, os: identity.os,
                             shareName: isMultiFile ? "Folder" : paths[0], fileCount: paths.count,
                             totalBytes: totalBytes, preview: Array(paths.prefix(8)), isMultiFile: isMultiFile)
        try await channel.send(P2PCrypto.encodeJsonInner(LANMessage.offer, payload: offer))
        try await channel.send(Data([LANMessage.ready]))
    }

    private static func expectClosed(_ channel: LANChannel, _ message: String) async throws {
        let result = await outcome { try await channel.receive(timeout: .seconds(5)) }
        let error = try failure(result, message)
        if case LANError.timedOut = error { throw TestFailure("Receiver failed to close the connection") }
    }

    private static func withLoopback<T>(_ run: (LANConnection, LANConnection) async throws -> T) async throws -> T {
        let listener = try LoopbackListener()
        defer { listener.listener.cancel() }
        let sender = LANConnection(try await listener.makeClient())
        let receiver = LANConnection(try await listener.acceptClient())
        defer { sender.close(); receiver.close() }
        return try await run(sender, receiver)
    }

    private static func outcome<T: Sendable>(_ operation: @Sendable () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await operation()) } catch { return .failure(error) }
    }

    private static func failure<T>(_ result: Result<T, Error>, _ message: String) throws -> Error {
        switch result {
        case .success: throw TestFailure(message)
        case .failure(let error): return error
        }
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw TestFailure(message) }
    }

    private static func expectRejected<T>(_ message: String, _ operation: () throws -> T) throws {
        do { _ = try operation() } catch { return }
        throw TestFailure(message)
    }

    private static func digest(_ url: URL) throws -> SHA256.Digest {
        SHA256.hash(data: try Data(contentsOf: url))
    }

    private static func children(_ url: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
    }

    private static func sampleBytes(count: Int) -> Data {
        Data((0..<count).lazy.map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 11)) })
    }

    private static func prepare(_ urls: [URL]) throws -> P2PPreparedShare {
        try P2PFileManifestBuilder.buildForLAN(from: urls)
    }

    private struct TestFailure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) { self.description = description }
    }

    private struct FileFixture: Sendable {
        let root: URL
        let source: URL
        let destination: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("verify-11lan-\(UUID().uuidString)", isDirectory: true)
            source = root.appendingPathComponent("source", isDirectory: true)
            destination = root.appendingPathComponent("received", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }

        func clean() { try? FileManager.default.removeItem(at: root) }

        func writeSource(_ relativePath: String, data: Data) throws -> URL {
            let url = source.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }

        func prepareLargeFile() throws -> (url: URL, prepared: P2PPreparedShare) {
            let url = try writeSource("midstream.bin", data: sampleBytes(count: 4_700_007))
            return (url, try prepare([url]))
        }

        func hasPrivateStaging() throws -> Bool {
            let entries = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            guard entries.count == 1, let staging = entries.first else { return false }
            var rootStat = stat()
            guard lstat(staging.path, &rootStat) == 0, rootStat.st_mode & (S_IFMT | 0o777) == (S_IFDIR | 0o700) else { return false }
            let content = staging.appendingPathComponent("files", isDirectory: true)
            var contentStat = stat()
            guard lstat(content.path, &contentStat) == 0, contentStat.st_mode & (S_IFMT | 0o777) == (S_IFDIR | 0o700) else { return false }
            let files = try FileManager.default.contentsOfDirectory(at: content, includingPropertiesForKeys: nil)
            guard files.count == 1, let file = files.first else { return false }
            var fileStat = stat()
            return lstat(file.path, &fileStat) == 0 && fileStat.st_mode & (S_IFMT | 0o777) == (S_IFREG | 0o600) && fileStat.st_size > 0
        }
    }

    private struct LoopbackListener {
        let listener: NWListener
        let ports: AsyncThrowingStream<NWEndpoint.Port, Error>
        let clients: AsyncThrowingStream<NWConnection, Error>

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: parameters)
            let (ports, portUpdates) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let (clients, clientUpdates) = AsyncThrowingStream<NWConnection, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port { portUpdates.yield(port) }
                    portUpdates.finish()
                case .failed(let error):
                    portUpdates.finish(throwing: error)
                    clientUpdates.finish(throwing: error)
                case .cancelled:
                    portUpdates.finish()
                    clientUpdates.finish()
                default: break
                }
            }
            listener.newConnectionHandler = { connection in
                if case .enqueued = clientUpdates.yield(connection) { return }
                connection.cancel()
            }
            listener.start(queue: DispatchQueue(label: "Verify11LAN.listener"))
            self.listener = listener
            self.ports = ports
            self.clients = clients
        }

        func makeClient() async throws -> NWConnection {
            var iterator = ports.makeAsyncIterator()
            guard let port = try await iterator.next() else { throw TestFailure("No IPv4 loopback listener port") }
            return NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        }

        func acceptClient() async throws -> NWConnection {
            var iterator = clients.makeAsyncIterator()
            guard let connection = try await iterator.next() else { throw TestFailure("IPv4 loopback listener accepted no client") }
            return connection
        }
    }

    private actor CodeObservations {
        private var sender: String?
        private var receiver: String?

        func recordSender(_ code: String) { sender = code }
        func recordReceiver(_ code: String) { receiver = code }
        func values() -> (String?, String?) { (sender, receiver) }
    }

    private actor ByteObservations {
        private(set) var maximum: UInt64 = 0
        private(set) var actionSucceeded = false

        func record(_ bytes: UInt64) { maximum = max(bytes, maximum) }

        func recordFirstPartial(_ bytes: UInt64) -> Bool {
            let isFirst = maximum == 0
            record(bytes)
            return isFirst
        }

        func recordAction(_ success: Bool) { actionSucceeded = success }
    }

    private static func verifyLANNotes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-verify-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LANNotesStore(fileURL: dir.appendingPathComponent("lan-notes.json"))
        let devA = UUID().uuidString.lowercased()
        let devB = UUID().uuidString.lowercased()

        // 1. Validation: empty, 5000 chars allowed, 5001 rejected, CRLF normalized, NUL rejected.
        var stateA = LANNotesState()
        try expectRejected("Empty note accepted") {
            _ = try stateA.add(text: "   \n\t ", authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 1_000)
        }
        try expectRejected("5001-char note accepted") {
            _ = try stateA.add(text: String(repeating: "a", count: 5_001), authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 1_001)
        }
        try expectRejected("Control character NUL accepted") {
            _ = try stateA.add(text: "bad\u{0000}text", authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 1_002)
        }

        let maxNote = try stateA.add(text: String(repeating: "x", count: 5_000), authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 1_000)
        try expect(maxNote.text.unicodeScalars.count == 5_000, "5000-char note truncated")
        let multiline = try stateA.add(text: "line1\r\nline2\tcol", authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 2_000)
        try expect(multiline.text == "line1\nline2\tcol", "CRLF was not normalized")
        for i in 3...5 {
            _ = try stateA.add(text: "note \(i)", authorDeviceID: devA, authorName: "MacBook Pro", nowMs: Int64(i * 1_000))
        }
        try expect(stateA.notes.count == 5, "Expected 5 notes")
        try expectRejected("6th note accepted above max limit") {
            _ = try stateA.add(text: "note 6", authorDeviceID: devA, authorName: "MacBook Pro", nowMs: 6_000)
        }

        // 2. Persistence across sessions (notes + tombstones survive reload).
        try expect(stateA.delete(id: maxNote.id, nowMs: 6_500), "Expected deletion to succeed")
        store.save(stateA)
        let reloaded = store.load()
        try expect(reloaded == stateA, "Reloaded notes state differs from saved state")
        try expect(reloaded.notes.count == 4, "Expected 4 active notes after manual delete")
        try expect(reloaded.deleted.contains { $0.id == maxNote.id }, "Tombstone was not persisted")

        // 3. Encrypted bidirectional TCP sync over LANChannel (0x39).
        var stateB = LANNotesState()
        let noteFromB = try stateB.add(text: "From Windows PC", authorDeviceID: devB, authorName: "Windows PC", nowMs: 7_000)
        // Re-inject the deleted note on B to verify A's tombstone wins and does not resurrect it.
        _ = stateB.merge(LANNotesPayload(notes: [maxNote], deleted: []))
        try expect(stateB.notes.contains { $0.id == maxNote.id }, "Fixture setup failed")

        let bStateBox = NotesStateBox(stateB)
        try await withLoopback { sender, receiver in
            async let receiverResult = LANTransfer.receiveIncoming(
                over: receiver,
                approval: { _, _ in nil },
                progress: { _, _ in },
                onNotesSync: { remote in
                    await bStateBox.mergeAndSnapshot(remote)
                }
            )
            let remotePayload = try await LANTransfer.syncNotes(over: sender, local: stateA.payload)
            let incomingResult = try await receiverResult
            guard case .notesSynced = incomingResult else {
                throw TestFailure("Expected notesSynced result")
            }
            _ = stateA.merge(remotePayload)
        }
        let finalB = await bStateBox.current()
        try expect(stateA.revision == finalB.revision, "Peers converged to different revisions")
        try expect(stateA.notes.count == 5 && finalB.notes.count == 5, "Expected 5 merged notes on both peers")
        try expect(stateA.notes.first?.id == noteFromB.id, "Newest note should appear first")
        try expect(!stateA.notes.contains { $0.id == maxNote.id } && !finalB.notes.contains { $0.id == maxNote.id },
                   "Deleted note resurrected during sync")
    }

    private actor NotesStateBox {
        private var state: LANNotesState
        init(_ state: LANNotesState) { self.state = state }
        func mergeAndSnapshot(_ incoming: LANNotesPayload) -> LANNotesPayload {
            _ = state.merge(incoming)
            return state.payload
        }
        func current() -> LANNotesState { state }
    }
}
