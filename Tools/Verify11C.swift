import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// verify-11c: Этап 11C — автономная проверка нативной прямой P2P-передачи DownDone-P2P-v1:
/// 1. Байт-в-байт крипто-паритет с Server/signaling/public/assets/share-crypto.js (initial + resume, ECDH/HKDF/HMAC/AEAD/resumeAuthKey).
/// 2. Строгий парсер DTLS-отпечатков SDP.
/// 3. AEAD-защита от подмены, replay, неверного направления/epoch и отклонение дублирующего REQUEST_RANGE.
/// 4. Полная передача через InMemoryP2PTransport: одиночный файл, 0-байт файл, многофайловая вложенная папка.
/// 5. Разрыв посередине + 6-часовой resume (mode=2) с валидным tailHash И откат при битом 1-байтовом tailHash.
/// 6. Обнаружение TOCTOU-изменения исходного файла во время передачи.
/// 7. Отклонение path traversal, symlink escape и коллизий NFC/NFD.
/// 8. P2PShareLinkResolver (preview-safe, до HTTPResolver) и отсутствие #secret / resumeToken в download-history.json + 0600 P2PResumeStore.
@main
struct Verify11C {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-verify-11c-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        // MARK: - 1. Crypto parity against share-crypto.js golden vectors

        print("— 1. Крипто-паритет Swift <-> share-crypto.js (initial + resume)")
        do {
            let sessionIdBytes = Data((1...16).map { UInt8($0) })
            let secretBytes = Data((0..<32).map { UInt8($0 + 0x20) })
            let resumeTokenBytes = Data((0..<32).map { UInt8(0xff - $0) })
            let nonceS = Data((0..<32).map { UInt8(($0 * 3) & 0xff) })
            let nonceR = Data((0..<32).map { UInt8(($0 * 7 + 5) & 0xff) })
            let fpS = "sha-256 " + (0..<32).map { String(format: "%02x", ($0 + 10) & 0xff) }.joined(separator: ":")
            let fpR = "sha-256 " + (0..<32).map { String(format: "%02x", ($0 + 80) & 0xff) }.joined(separator: ":")

            check(
                P2PCrypto.base64UrlEncode(sessionIdBytes) == "AQIDBAUGBwgJCgsMDQ4PEA",
                "base64url encode sessionId совпадает с share-crypto.js"
            )
            check(
                P2PCrypto.base64UrlEncode(secretBytes) == "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8",
                "base64url encode secret совпадает с share-crypto.js"
            )
            let initialProof = try P2PCrypto.computeSignalingInitialProof(
                secretBytes: secretBytes,
                nonce: "deadbeef0123456789"
            )
            check(
                initialProof == "4055ead45828e2972c45e44aeacb92ef6de49d1282bb2af7cf03bbdd43656cef",
                "Доказательство первого подключения совпадает с браузерным вектором"
            )

            let rak = try P2PCrypto.deriveResumeAuthKey(resumeTokenBytes: resumeTokenBytes)
            check(
                P2PCrypto.bytesToHex(rak) == "2e54a7b4825ad7ef6943a66f77088552f6d3e1f2ec0ed37bf33ee8fd2ae5cadf",
                "deriveResumeAuthKey байт-в-байт совпадает с share-crypto.js"
            )
            let resumeProof = try P2PCrypto.computeSignalingResumeProof(
                resumeTokenBytes: resumeTokenBytes,
                nonce: "deadbeef0123456789"
            )
            check(
                resumeProof == "4c9d96ef2bc7ec158c1a797847d033b9947aa071345c6eeff2a408267b32df0d",
                "computeSignalingResumeProof байт-в-байт совпадает с share-crypto.js"
            )

            // Fixed ECDH P-256 keys from share-crypto.js vector
            let sPrivRaw = try P2PCrypto.hexToBytes("06d3b4a004c2844b1440a7478bafc8a8afcc6f6e5d87b5af8b0bb5e5f5bdc63c")
            let rPrivRaw = try P2PCrypto.hexToBytes("1275242d6c1b10ae45b9893922a0ebb094e53cb61d539eed1b3670600a441b41")
            let sPriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: sPrivRaw)
            let rPriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: rPrivRaw)
            let sPubBytes = sPriv.publicKey.x963Representation
            let rPubBytes = rPriv.publicKey.x963Representation

            check(
                P2PCrypto.bytesToHex(sPubBytes)
                    == "0463a62d7dc94038050b4a9e931b8a7a68287542527d940e139582169ab612836628b784a9d3e7e858142f9d38589268c1c466509a2ca3ec199498d9edb3ad265a",
                "X9.63 public key sender совпадает с WebCrypto raw export"
            )
            check(
                P2PCrypto.bytesToHex(rPubBytes)
                    == "0448d8e085fa9c085e3deb0ac74c22e776b47ec67285b3dc60f53c16aacd6e7b3ac5f00f35f76f0879285489f8d9ca7c3f5d4213768343b7ee10bd99afd98e9c23",
                "X9.63 public key receiver совпадает с WebCrypto raw export"
            )

            // Initial mode (0x01)
            let thInit = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sessionIdBytes,
                mode: P2PWire.modeInitial,
                fpSender: fpS,
                fpReceiver: fpR,
                pubSender: sPubBytes,
                pubReceiver: rPubBytes,
                nonceSender: nonceS,
                nonceReceiver: nonceR
            )
            check(
                P2PCrypto.bytesToHex(thInit) == "cd10cccc67f202fee27bc81568689fe1606b118dcdeb59cfceee54dc48f50f43",
                "transcriptHash (mode=1) байт-в-байт совпадает с share-crypto.js"
            )
            let sKeysInit = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: sessionIdBytes,
                secretBytes: secretBytes,
                localPrivateKey: sPriv,
                remotePublicKeyBytes: rPubBytes,
                transcriptHash: thInit
            )
            let rKeysInit = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: sessionIdBytes,
                secretBytes: secretBytes,
                localPrivateKey: rPriv,
                remotePublicKeyBytes: sPubBytes,
                transcriptHash: thInit
            )
            let authSInit = P2PCrypto.computeAuthMessage(authKey: sKeysInit.authKey, transcriptHash: thInit, role: .sender)
            let authRInit = P2PCrypto.computeAuthMessage(authKey: rKeysInit.authKey, transcriptHash: thInit, role: .receiver)
            check(
                P2PCrypto.bytesToHex(authSInit) == "039f6bd7aba102fe0a9a92f37334b49762b16e8f0363b5e850d32c306d78b20e70",
                "AUTH_SENDER (mode=1) байт-в-байт совпадает с share-crypto.js"
            )
            check(
                P2PCrypto.bytesToHex(authRInit) == "0468fe00113cfba2bd9c3fdbf450600d069517430ff1365b59b89f61706753400d",
                "AUTH_RECEIVER (mode=1) байт-в-байт совпадает с share-crypto.js"
            )
            let initCipherS = try P2PSessionCipher(sessionKey: sKeysInit.sessionKey, sessionIdBytes: sessionIdBytes, localRole: .sender, epoch: 0)
            let initFrame0 = try initCipherS.encrypt(Data("parity-initial".utf8))
            check(
                P2PCrypto.bytesToHex(initFrame0) == "100100000000000000000000003f4ebce7d9d5d6e6cef4e6df3bc82c570ae5d7d2020fc4a32de194a923c3",
                "AEAD frame0 (mode=1) байт-в-байт совпадает с share-crypto.js"
            )

            // Resume mode (0x02)
            let thRes = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sessionIdBytes,
                mode: P2PWire.modeResume,
                fpSender: fpS,
                fpReceiver: fpR,
                pubSender: sPubBytes,
                pubReceiver: rPubBytes,
                nonceSender: nonceS,
                nonceReceiver: nonceR
            )
            check(
                P2PCrypto.bytesToHex(thRes) == "a2fe524ae16f62b5497e51e368a7d06be7fd47427496bcdc135ad242b3b0896a",
                "transcriptHash (mode=2) байт-в-байт совпадает с share-crypto.js"
            )
            let sKeysRes = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeResume,
                sessionIdBytes: sessionIdBytes,
                secretBytes: secretBytes,
                resumeTokenBytes: resumeTokenBytes,
                localPrivateKey: sPriv,
                remotePublicKeyBytes: rPubBytes,
                transcriptHash: thRes
            )
            let authSRes = P2PCrypto.computeAuthMessage(authKey: sKeysRes.authKey, transcriptHash: thRes, role: .sender)
            let authRRes = P2PCrypto.computeAuthMessage(authKey: sKeysRes.authKey, transcriptHash: thRes, role: .receiver)
            check(
                P2PCrypto.bytesToHex(authSRes) == "031a476ee12b8f761dee60630ed16bf8889f1bc2352c1fe0641c851dafda730772",
                "AUTH_SENDER (mode=2) байт-в-байт совпадает с share-crypto.js"
            )
            check(
                P2PCrypto.bytesToHex(authRRes) == "04b73f843942a56c36f7acb128e7eb0f0a72caa188ebf52aeb970e15e55cf69970",
                "AUTH_RECEIVER (mode=2) байт-в-байт совпадает с share-crypto.js"
            )
            let resCipherS = try P2PSessionCipher(sessionKey: sKeysRes.sessionKey, sessionIdBytes: sessionIdBytes, localRole: .sender, epoch: 0)
            let resFrame0 = try resCipherS.encrypt(Data("parity-resume".utf8))
            check(
                P2PCrypto.bytesToHex(resFrame0) == "10010000000000000000000000c85fe97107a058809cb64091f058dc7db6aeff5d0f15fb2c66c7fadc4e",
                "AEAD frame0 (mode=2) байт-в-байт совпадает с share-crypto.js"
            )

            // Non-zero epoch AEAD frame parity
            let fixedKey = SymmetricKey(data: Data((0..<32).map { UInt8(($0 * 11 + 3) & 0xff) }))
            let epochCipher = try P2PSessionCipher(sessionKey: fixedKey, sessionIdBytes: sessionIdBytes, localRole: .sender, epoch: 0x010203)
            let epochFrame = try epochCipher.encrypt(Data("hello-downdone-p2p".utf8))
            check(
                P2PCrypto.bytesToHex(epochFrame) == "100101020300000000000000003c7651d19026d654883841641b91f5acc013f898402c8b0a9c911f8e1749a6604cc2",
                "AEAD frame с epoch=0x010203 байт-в-байт совпадает с share-crypto.js"
            )
        } catch {
            check(false, "Крипто-паритет упал: \(error.localizedDescription)")
        }

        // MARK: - 2. Strict DTLS Fingerprint Parser & AEAD Security

        print("— 2. Строгий парсер DTLS-отпечатков и AEAD tamper/replay/epoch")
        do {
            let fpUpper = (0..<32).map { String(format: "%02X", $0) }.joined(separator: ":")
            let fpLower = fpUpper.lowercased()
            let fpOther = (0..<32).map { String(format: "%02x", 255 - $0) }.joined(separator: ":")

            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "v=0\r\na=fingerprint:SHA-256 \(fpUpper)\r\n")) == "sha-256 \(fpLower)",
                "DTLS: валидный uppercase SHA-256 нормализуется в lowercase"
            )
            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "a=fingerprint:sha-256 \(fpUpper)\r\na=fingerprint:sha-256 \(fpLower)")) == "sha-256 \(fpLower)",
                "DTLS: дубликат одинакового отпечатка допустим (1 уникальный)"
            )
            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "v=0\r\nm=application 9 UDP/DTLS/SCTP\r\n")) == nil,
                "DTLS: 0 отпечатков отклоняется"
            )
            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "a=fingerprint:sha-256 \(fpLower)\r\na=fingerprint:sha-256 \(fpOther)")) == nil,
                "DTLS: 2 разных отпечатка отклоняются"
            )
            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "a=fingerprint:sha-1 \(String(fpLower.prefix(59)))")) == nil,
                "DTLS: non-sha-256 (sha-1) отклоняется"
            )
            check(
                (try? P2PCrypto.extractDtlsFingerprint(sdp: "a=FINGERPRINT:sha-256 \(fpLower)")) == nil,
                "DTLS: некорректный регистр атрибута a=FINGERPRINT отклоняется"
            )

            // AEAD tamper, replay, wrong epoch, wrong direction
            let sid = P2PCrypto.randomBytes(count: 16)
            let symKey = SymmetricKey(size: .bits256)
            let tx = try P2PSessionCipher(sessionKey: symKey, sessionIdBytes: sid, localRole: .sender, epoch: 1)
            let rx = try P2PSessionCipher(sessionKey: symKey, sessionIdBytes: sid, localRole: .receiver, epoch: 1)
            let rxWrongEpoch = try P2PSessionCipher(sessionKey: symKey, sessionIdBytes: sid, localRole: .receiver, epoch: 2)
            let rxWrongDir = try P2PSessionCipher(sessionKey: symKey, sessionIdBytes: sid, localRole: .sender, epoch: 1)

            let f0 = try tx.encrypt(Data("msg-0".utf8))
            let f1 = try tx.encrypt(Data("msg-1".utf8))

            // Tamper 1 bit in ciphertext
            var tampered = f0
            tampered[tampered.count - 1] ^= 0x01
            check((try? rx.decrypt(tampered)) == nil, "AEAD: 1-битная подмена тега отклоняется")
            check(rx.recvSeq == 0, "AEAD: после неудачной расшифровки recvSeq не инкрементируется")

            // Wrong epoch & direction
            check((try? rxWrongEpoch.decrypt(f0)) == nil, "AEAD: неверный epoch отклоняется")
            check((try? rxWrongDir.decrypt(f0)) == nil, "AEAD: неверное направление dir отклоняется")

            // Out-of-order seq=1 before seq=0
            check((try? rx.decrypt(f1)) == nil, "AEAD: out-of-order seq=1 до seq=0 отклоняется")

            // Valid seq=0 then replay seq=0
            let pt0 = try rx.decrypt(f0)
            check(pt0 == Data("msg-0".utf8), "AEAD: валидный seq=0 расшифрован")
            check((try? rx.decrypt(f0)) == nil, "AEAD: повтор (replay) seq=0 отклоняется")
            let pt1 = try rx.decrypt(f1)
            check(pt1 == Data("msg-1".utf8), "AEAD: валидный seq=1 расшифрован")
        } catch {
            check(false, "DTLS/AEAD тест упал: \(error.localizedDescription)")
        }

        // MARK: - 3. Duplicate REQUEST_RANGE rejection during active streaming

        print("— 3. Отклонение дублирующего REQUEST_RANGE во время активного стриминга")
        do {
            let srcFile = testRoot.appendingPathComponent("dup-range.bin")
            try P2PCrypto.randomBytes(count: 300_000).write(to: srcFile)
            let prepared = try P2PFileManifestBuilder.build(from: [srcFile])

            let sid = P2PCrypto.randomBytes(count: 16)
            let secret = P2PCrypto.randomBytes(count: 32)
            let resumeTok = P2PCrypto.randomBytes(count: 32)
            let pair = InMemoryP2PTransport.makePair()

            let senderHooks = P2PSenderHooks(
                onClaimRequired: { _ in },
                onAuthRejected: {},
                onTransferStarted: {},
                onProgress: { _, _ in },
                onTransferComplete: { _ in }
            )
            let sender = P2PSenderProtocolSession(
                preparedShare: prepared,
                sessionIdBytes: sid,
                secretBytes: secret,
                resumeTokenBytes: resumeTok,
                mode: P2PWire.modeInitial,
                transport: pair.sender,
                hooks: senderHooks
            )

            // Pair SDP handshake manually to open transports
            try pair.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            guard let offerSDP = pair.sender.localSDP else { throw P2PShareError.protocolError("no offer") }
            try pair.receiver.setRemoteDescription(sdp: offerSDP, type: "offer")
            guard let answerSDP = pair.receiver.localSDP else { throw P2PShareError.protocolError("no answer") }
            try pair.sender.setRemoteDescription(sdp: answerSDP, type: "answer")

            // Drive manual receiver handshake so we can send 2 consecutive REQUEST_RANGE frames
            try await sender.handleTransportOpen()
            let rKP = P2PCrypto.generateEphemeralKeyPair()
            let rNonce = P2PCrypto.randomBytes(count: 32)
            let helloR = try P2PCrypto.encodeHello(type: P2PWire.msgHelloReceiver, mode: P2PWire.modeInitial, publicKeyBytes: rKP.publicKeyBytes, nonce: rNonce)

            // Read HELLO_SENDER from receiver.events
            var helloSenderData: Data?
            var eventIter = pair.receiver.events.makeAsyncIterator()
            while let ev = await eventIter.next() {
                if case .dataChannelMessage(let d) = ev {
                    helloSenderData = d
                    break
                }
            }
            let helloS = try P2PCrypto.decodeHello(helloSenderData!, expectedType: P2PWire.msgHelloSender)
            let fpS = try P2PCrypto.extractDtlsFingerprint(sdp: offerSDP)
            let fpR = try P2PCrypto.extractDtlsFingerprint(sdp: answerSDP)
            let th = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sid,
                mode: P2PWire.modeInitial,
                fpSender: fpS,
                fpReceiver: fpR,
                pubSender: helloS.publicKeyBytes,
                pubReceiver: rKP.publicKeyBytes,
                nonceSender: helloS.nonce,
                nonceReceiver: rNonce
            )
            let rDerived = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: sid,
                secretBytes: secret,
                localPrivateKey: rKP.privateKey,
                remotePublicKeyBytes: helloS.publicKeyBytes,
                transcriptHash: th
            )
            let rCipher = try P2PSessionCipher(sessionKey: rDerived.sessionKey, sessionIdBytes: sid, localRole: .receiver, epoch: 0)
            try await sender.handleIncomingMessage(helloR)
            let authR = P2PCrypto.computeAuthMessage(authKey: rDerived.authKey, transcriptHash: th, role: .receiver)
            try await sender.handleIncomingMessage(authR)

            // First REQUEST_RANGE with tiny credit (65536 < 300000) so sender stays in .streaming waiting for credit
            let req1 = P2PRequestRangePayload(fileId: 0, offset: 0, tailHash: nil, creditBytes: 65_536)
            let frame1 = try rCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: req1))
            try await sender.handleIncomingMessage(frame1)

            // Second REQUEST_RANGE while streaming -> MUST throw protocolError
            let req2 = P2PRequestRangePayload(fileId: 0, offset: 0, tailHash: nil, creditBytes: 65_536)
            let frame2 = try rCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: req2))
            var rejectedDup = false
            do {
                try await sender.handleIncomingMessage(frame2)
            } catch {
                rejectedDup = true
            }
            check(rejectedDup, "Отправитель отклонил дублирующий REQUEST_RANGE во время активного стриминга")
            pair.sender.close()
            pair.receiver.close()
        } catch {
            check(false, "Тест дублирующего REQUEST_RANGE упал: \(error.localizedDescription)")
        }

        // MARK: - 4. Full InMemoryP2PTransport transfers (single, 0-byte, nested multi-file)

        print("— 4. Полная передача через InMemoryP2PTransport (одиночный, 0-байт, вложенная папка)")
        do {
            // 4a. Single multi-chunk file (~350 KiB)
            let singleSrc = testRoot.appendingPathComponent("single-movie.bin")
            let singleData = P2PCrypto.randomBytes(count: 350_000)
            try singleData.write(to: singleSrc)
            let singleDstDir = testRoot.appendingPathComponent("out-single", isDirectory: true)
            let singleResult = try await runInMemoryTransfer(sourceURLs: [singleSrc], destinationDir: singleDstDir, stagingRoot: testRoot.appendingPathComponent("stg-single", isDirectory: true))
            let deliveredSingle = singleDstDir.appendingPathComponent("single-movie.bin")
            check(singleResult.claimCalled && singleResult.completeCalled, "Single file: CLAIM и COMPLETE вызваны")
            check(FileManager.default.fileExists(atPath: deliveredSingle.path), "Single file: сохранён на диск")
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: deliveredSingle) == P2PCrypto.bytesToHex(Data(SHA256.hash(data: singleData))),
                "Single file: SHA-256 совпадает"
            )

            // 4b. 0-byte empty file
            let zeroSrc = testRoot.appendingPathComponent("empty.txt")
            try Data().write(to: zeroSrc)
            let zeroDstDir = testRoot.appendingPathComponent("out-zero", isDirectory: true)
            let zeroResult = try await runInMemoryTransfer(sourceURLs: [zeroSrc], destinationDir: zeroDstDir, stagingRoot: testRoot.appendingPathComponent("stg-zero", isDirectory: true))
            let deliveredZero = zeroDstDir.appendingPathComponent("empty.txt")
            check(zeroResult.completeCalled && FileManager.default.fileExists(atPath: deliveredZero.path), "0-byte file: передан и подтверждён")
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: deliveredZero) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                "0-byte file: SHA-256 пустого файла совпадает"
            )

            // 4c. Multi-file nested folder with Cyrillic names & non-overwrite disambiguation
            let folderSrc = testRoot.appendingPathComponent("Проект-2026", isDirectory: true)
            let sub1 = folderSrc.appendingPathComponent("Документы", isDirectory: true)
            let sub2 = folderSrc.appendingPathComponent("Медиа/Исходники", isDirectory: true)
            try FileManager.default.createDirectory(at: sub1, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sub2, withIntermediateDirectories: true)

            let f1Data = Data("Привет, DownDone P2P!\n".utf8)
            let f2Data = P2PCrypto.randomBytes(count: 140_000)
            let f3Data = Data()
            try f1Data.write(to: sub1.appendingPathComponent("Отчёт.txt"))
            try f2Data.write(to: sub2.appendingPathComponent("клип.bin"))
            try f3Data.write(to: folderSrc.appendingPathComponent("пусто.txt"))

            let multiDstDir = testRoot.appendingPathComponent("out-multi", isDirectory: true)
            // Pre-create existing folder to prove non-overwrite creates "Проект-2026 (2)"
            try FileManager.default.createDirectory(at: multiDstDir.appendingPathComponent("Проект-2026", isDirectory: true), withIntermediateDirectories: true)

            let multiResult = try await runInMemoryTransfer(sourceURLs: [folderSrc], destinationDir: multiDstDir, stagingRoot: testRoot.appendingPathComponent("stg-multi", isDirectory: true))
            let outFolder = multiDstDir.appendingPathComponent("Проект-2026 (2)", isDirectory: true)
            check(multiResult.completeCalled, "Nested folder: передача завершена с TRANSFER_COMPLETE_ACK(disk_saved)")
            check(
                (try? P2PFileManifestBuilder.computeFileSHA256(fileURL: outFolder.appendingPathComponent("Документы/Отчёт.txt")))
                    == P2PCrypto.bytesToHex(Data(SHA256.hash(data: f1Data))),
                "Nested folder: Документы/Отчёт.txt SHA-256 совпадает"
            )
            check(
                (try? P2PFileManifestBuilder.computeFileSHA256(fileURL: outFolder.appendingPathComponent("Медиа/Исходники/клип.bin")))
                    == P2PCrypto.bytesToHex(Data(SHA256.hash(data: f2Data))),
                "Nested folder: Медиа/Исходники/клип.bin SHA-256 совпадает"
            )
            check(
                (try? P2PFileManifestBuilder.computeFileSHA256(fileURL: outFolder.appendingPathComponent("пусто.txt")))
                    == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                "Nested folder: пусто.txt (0 байт) SHA-256 совпадает"
            )
        } catch {
            check(false, "Передача через InMemoryP2PTransport упала: \(error.localizedDescription)")
        }

        // MARK: - 5. Mid-transfer disconnect + 6h resume (valid tailHash & corrupted 1-byte tailHash)

        print("— 5. Разрыв + resume (mode=2): валидный tailHash и откат при битом 1-байтовом tailHash")
        do {
            let resumeSrc = testRoot.appendingPathComponent("resumable.bin")
            let resumePayload = P2PCrypto.randomBytes(count: 512_000)
            let expectedResumeSHA = P2PCrypto.bytesToHex(Data(SHA256.hash(data: resumePayload)))
            try resumePayload.write(to: resumeSrc)

            // 5a. Valid tailHash resume from 200 KiB partial file
            let stgValid = testRoot.appendingPathComponent("stg-resume-valid", isDirectory: true)
            try FileManager.default.createDirectory(at: stgValid, withIntermediateDirectories: true)
            let partialOffset: UInt64 = 200_000
            try resumePayload.prefix(Int(partialOffset)).write(to: stgValid.appendingPathComponent("resumable.bin"))
            let outValid = testRoot.appendingPathComponent("out-resume-valid", isDirectory: true)
            let validRes = try await runInMemoryResumeTransfer(
                sourceURL: resumeSrc,
                stagingRoot: stgValid,
                destinationDir: outValid,
                startOffset: partialOffset
            )
            check(validRes.completeCalled, "Resume (валидный tailHash): успешно завершён")
            check(validRes.minChunkOffsetSent == partialOffset, "Resume (валидный tailHash): отправитель продолжил ровно со смещения \(partialOffset), не переотправляя префикс")
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: outValid.appendingPathComponent("resumable.bin")) == expectedResumeSHA,
                "Resume (валидный tailHash): итоговый SHA-256 совпадает"
            )

            // 5b. Corrupted 1-byte tailHash -> sender rolls back acceptedOffset to 0 -> receiver recovers full file!
            let stgCorrupt = testRoot.appendingPathComponent("stg-resume-corrupt", isDirectory: true)
            try FileManager.default.createDirectory(at: stgCorrupt, withIntermediateDirectories: true)
            var badPrefix = Data(resumePayload.prefix(Int(partialOffset)))
            badPrefix[badPrefix.count - 10] ^= 0xff // Flip 1 byte in tailHash window!
            try badPrefix.write(to: stgCorrupt.appendingPathComponent("resumable.bin"))
            let outCorrupt = testRoot.appendingPathComponent("out-resume-corrupt", isDirectory: true)
            let corruptRes = try await runInMemoryResumeTransfer(
                sourceURL: resumeSrc,
                stagingRoot: stgCorrupt,
                destinationDir: outCorrupt,
                startOffset: partialOffset
            )
            check(corruptRes.completeCalled, "Resume (битый tailHash): откат к 0 и успешное завершение")
            check(corruptRes.minChunkOffsetSent == 0, "Resume (битый tailHash): отправитель отклонил tailHash и откатил acceptedOffset к 0")
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: outCorrupt.appendingPathComponent("resumable.bin")) == expectedResumeSHA,
                "Resume (битый tailHash): итоговый SHA-256 после отката совпадает"
            )
        } catch {
            check(false, "Тест resume (mode=2) упал: \(error.localizedDescription)")
        }

        // MARK: - 6. TOCTOU file modification detection

        print("— 6. Обнаружение TOCTOU-модификации файла")
        do {
            let toctouFile = testRoot.appendingPathComponent("toctou.bin")
            try Data(repeating: 0x41, count: 4096).write(to: toctouFile)
            let prepared = try P2PFileManifestBuilder.build(from: [toctouFile])
            let snap = prepared.orderedSnapshots[0]

            // Modify file size/content after manifest snapshot
            try Data(repeating: 0x42, count: 4097).write(to: toctouFile)

            var caughtTOCTOU = false
            do {
                let fd = try P2PFileManifestBuilder.openVerifiedReadDescriptor(for: snap)
                Darwin.close(fd)
            } catch P2PShareError.fileModifiedTOCTOU {
                caughtTOCTOU = true
            }
            check(caughtTOCTOU, "TOCTOU: модификация файла после создания манифеста немедленно отклонена")
        } catch {
            check(false, "TOCTOU тест упал: \(error.localizedDescription)")
        }

        // MARK: - 7. Path traversal, symlink escape & NFC/NFD collision rejection

        print("— 7. Отклонение path traversal, symlink escape и коллизий имён")
        do {
            for badPath in ["../secret.txt", "a/../../etc/passwd", "/etc/passwd", "a\\b.txt", "C:file.txt", "a//b.txt", "bad\u{0000}name.txt"] {
                check((try? P2PPathPolicy.validateRelPath(badPath)) == nil, "PathPolicy отклоняет «\(badPath.debugDescription)»")
            }

            // Symlink escape
            let outsideFile = testRoot.appendingPathComponent("outside-secret.txt")
            try Data("top-secret".utf8).write(to: outsideFile)
            let escapeDir = testRoot.appendingPathComponent("escape-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: escapeDir.appendingPathComponent("evil-link.txt"),
                withDestinationURL: outsideFile
            )
            var caughtSymlink = false
            do {
                _ = try P2PFileManifestBuilder.build(from: [escapeDir])
            } catch P2PShareError.symlinkEscape {
                caughtSymlink = true
            }
            check(caughtSymlink, "ManifestBuilder отклоняет symlink escape за пределы выбранной папки")

            // Case / Unicode collision in manifest validation
            let collidingManifest = P2PManifest(
                shareName: "Test",
                totalSize: 20,
                isMultiFile: true,
                files: [
                    P2PFileEntry(id: 0, relPath: "ReadMe.txt", size: 10),
                    P2PFileEntry(id: 1, relPath: "readme.txt", size: 10)
                ]
            )
            check(
                (try? P2PCrypto.validateManifest(collidingManifest, mode: P2PWire.modeInitial)) == nil,
                "validateManifest отклоняет регистронезависимую коллизию имён"
            )
        } catch {
            check(false, "Тест безопасности путей упал: \(error.localizedDescription)")
        }

        // MARK: - 8. P2PShareLinkResolver preview-safety, History Redaction & 0600 ResumeStore

        print("— 8. P2PShareLinkResolver, отсутствие секретов в download-history.json и права 0600 P2PResumeStore")
        do {
            let sidStr = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let secretStr = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let resumeTokHex = P2PCrypto.bytesToHex(P2PCrypto.randomBytes(count: 32))

            let httpsShareURL = URL(string: "https://dd.denbych.com/s/\(sidStr)#\(secretStr)")!
            let deepLinkURL = URL(string: "downdone://share?id=\(sidStr)#\(secretStr)")!

            let registry = ProviderRegistry()
            let resolverForHttps = registry.resolver(for: httpsShareURL)
            let resolverForDeep = registry.resolver(for: deepLinkURL)
            check(resolverForHttps?.providerID == .p2pShare, "ProviderRegistry направляет https://dd.denbych.com/s/... в P2PShareLinkResolver ДО HTTPResolver")
            check(resolverForDeep?.providerID == .p2pShare, "ProviderRegistry направляет downdone://share?id=... в P2PShareLinkResolver")

            // Preview-safe resolve (no network needed — finishes instantaneously offline)
            let resolved = try await registry.resolve(httpsShareURL)
            check(resolved != nil && resolved?.providerID == .p2pShare, "P2PShareLinkResolver.resolve работает без сети (preview-safe)")
            check(resolved?.normalizedURL.fragment == nil, "normalizedURL не содержит #secret")
            check(resolved?.normalizedURL.absoluteString.contains(secretStr) == false, "normalizedURL полностью очищен от секрета")
            check(resolved?.originalURL.fragment == secretStr, "originalURL сохраняет #secret в памяти для transientSourceURL")

            // Enqueue via LinkDownloadViewModel -> DownloadManager -> DownloadHistoryStore
            let vm = LinkDownloadViewModel(registry: registry, initialText: httpsShareURL.absoluteString)
            vm.destinationDirectory = testRoot
            await vm.resolveCurrentLink()
            check(vm.phase == .resolved && vm.canDownload, "LinkDownloadViewModel распознаёт P2P-ссылку и активирует «Скачать»")
            let requests = vm.buildDownloadRequests()
            check(requests.count == 1 && requests[0].engineID == .p2pShare, "LinkDownloadViewModel формирует DownloadRequest с engineID = .p2pShare")
            check(!requests[0].sourcePath.contains(secretStr), "DownloadRequest.sourcePath не содержит #secret")
            check(requests[0].transientSourceURL?.fragment == secretStr, "DownloadRequest.transientSourceURL передаёт #secret в память")

            let historyURL = testRoot.appendingPathComponent("download-history.json")
            let dummyP2PEngine = NoOpP2PEngine()
            let manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: historyURL),
                p2pEngine: dummyP2PEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let jobID = manager.enqueue(requests)[0]
            try? await Task.sleep(nanoseconds: 150_000_000)
            manager.saveHistoryNow()

            let historyText = try String(contentsOf: historyURL, encoding: .utf8)
            check(!historyText.contains(secretStr), "download-history.json НЕ содержит #secret")
            check(!historyText.contains("#"), "download-history.json НЕ содержит URL-фрагмента")
            check(!historyText.contains(resumeTokHex), "download-history.json НЕ содержит resumeToken")
            let reloadedJobs = DownloadHistoryStore(fileURL: historyURL).load()
            check(
                reloadedJobs.first(where: { $0.id == jobID })?.sourcePath == "https://dd.denbych.com/s/\(sidStr)",
                "download-history.json хранит только redacted URL"
            )

            // P2PResumeStore 0600 permissions + deletion on expiry & cancel
            let resumeDir = testRoot.appendingPathComponent("p2p-resume", isDirectory: true)
            let resumeStore = P2PResumeStore(baseDirectory: resumeDir)
            let sampleManifest = P2PManifest(
                shareName: "doc.pdf",
                totalSize: 100,
                isMultiFile: false,
                files: [P2PFileEntry(id: 0, relPath: "doc.pdf", size: 100)]
            )
            let expiresRounded = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600)
            let state = P2PReceiverResumeState(
                jobID: jobID,
                sessionId: sidStr,
                baseURLString: "https://dd.denbych.com",
                secretString: secretStr,
                resumeTokenHex: resumeTokHex,
                manifest: sampleManifest,
                currentFileIndex: 0,
                currentFileOffset: 50,
                completedFiles: [],
                stagingRootPath: resumeStore.stagingDirectory(for: jobID).path,
                destinationDirectoryPath: testRoot.path,
                allowOverwrite: false,
                expiresAt: expiresRounded
            )
            try resumeStore.save(state)
            let statePath = resumeStore.stateFileURL(for: jobID).path
            let fileAttrs = try FileManager.default.attributesOfItem(atPath: statePath)
            let perms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            check((perms & 0o777) == 0o600, "P2PResumeStore создаёт файл с правами строго 0600")
            check(resumeStore.load(jobID: jobID) == state, "P2PResumeStore корректно читает валидное состояние")

            // Expiry auto-deletes
            check(
                resumeStore.load(jobID: jobID, now: Date().addingTimeInterval(7200)) == nil,
                "P2PResumeStore отклоняет и удаляет просроченное состояние (>6ч)"
            )
            check(
                !FileManager.default.fileExists(atPath: statePath),
                "P2PResumeStore удалил просроченный файл с диска"
            )
        } catch {
            check(false, "Тест Resolver/History/ResumeStore упал: \(error.localizedDescription)")
        }

        // MARK: - 9. Security & QA Regression Suite (H1, M1–M4, L1, L4–L6)

        print("— 9. Регрессии Security & QA (H1, M1–M4, L1, L4–L6)")
        do {
            // M1: BiDi overrides, whitespace-padded . / .., >255 UTF-8 bytes, !isMultiFile with >1 file
            for badName in ["safe\u{202E}gpj.exe", "a\u{2066}b", "a\u{061C}b", "   ", " . ", " .. ", String(repeating: "я", count: 130)] {
                check((try? P2PPathPolicy.validateShareName(badName)) == nil, "M1: validateShareName отклоняет небезопасное имя")
                check((try? P2PPathPolicy.validateRelPath("dir/\(badName)")) == nil, "M1: validateRelPath отклоняет небезопасный сегмент")
            }
            let invalidSingleManifest = P2PManifest(
                shareName: "bad",
                totalSize: 20,
                isMultiFile: false,
                files: [
                    P2PFileEntry(id: 0, relPath: "a.bin", size: 10),
                    P2PFileEntry(id: 1, relPath: "b.bin", size: 10)
                ]
            )
            check(
                (try? P2PCrypto.validateManifest(invalidSingleManifest, mode: P2PWire.modeInitial)) == nil,
                "M1: validateManifest отклоняет isMultiFile=false с 2 файлами"
            )

            // M2: 0-byte CHUNK rejected by decodeChunkInner
            let zeroChunk = P2PCrypto.encodeChunkInner(fileId: 0, offset: 0, payload: Data())
            check((try? P2PCrypto.decodeChunkInner(zeroChunk)) == nil, "M2: decodeChunkInner отклоняет 0-байтный CHUNK")

            // M3: effectiveChunkSize for 16 KiB SCTP peer produces encrypted frame <= 16384
            let chunkFor16K = InMemoryP2PTransport.effectiveChunkSize(forNegotiatedMaxMessageSize: 16_384)
            let sampleChunkInner = P2PCrypto.encodeChunkInner(fileId: 0, offset: 0, payload: Data(repeating: 0x55, count: chunkFor16K))
            let sid16 = P2PCrypto.randomBytes(count: 16)
            let cipher16 = try P2PSessionCipher(sessionKey: SymmetricKey(size: .bits256), sessionIdBytes: sid16, localRole: .sender, epoch: 0)
            let enc16 = try cipher16.encrypt(sampleChunkInner)
            check(chunkFor16K == 16_320 && enc16.count <= 16_384, "M3: effectiveChunkSize(16384)=\(chunkFor16K), зашифрованный кадр=\(enc16.count) <= 16384")

            // L5: non-zero startIndex Data slices in decrypt / verifyAuthMessage / decodeJsonInner
            let sidSlice = P2PCrypto.randomBytes(count: 16)
            let keySlice = SymmetricKey(size: .bits256)
            let txS = try P2PSessionCipher(sessionKey: keySlice, sessionIdBytes: sidSlice, localRole: .sender, epoch: 0)
            let rxS = try P2PSessionCipher(sessionKey: keySlice, sessionIdBytes: sidSlice, localRole: .receiver, epoch: 0)
            let innerJson = try P2PCrypto.encodeJsonInner(P2PWire.innerCreditUpdate, payload: P2PCreditUpdatePayload(fileId: 0, grantBytes: 1024))
            let rawFrame = try txS.encrypt(innerJson)
            let paddedFrame = Data([0xaa, 0xbb, 0xcc]) + rawFrame
            let slicedFrame = paddedFrame[3..<paddedFrame.endIndex]
            let decryptedSliced = try rxS.decrypt(slicedFrame)
            let paddedJson = Data([0xde, 0xad]) + decryptedSliced
            let decodedSliced = try P2PCrypto.decodeJsonInner(paddedJson[2..<paddedJson.endIndex], expectedType: P2PWire.innerCreditUpdate, as: P2PCreditUpdatePayload.self)
            check(decodedSliced.grantBytes == 1024, "L5: decrypt и decodeJsonInner безопасно работают с Data slice (startIndex > 0)")

            let authRaw = P2PCrypto.computeAuthMessage(authKey: keySlice, transcriptHash: P2PCrypto.randomBytes(count: 32), role: .sender)
            let thSlice = P2PCrypto.randomBytes(count: 32)
            let authMsg = P2PCrypto.computeAuthMessage(authKey: keySlice, transcriptHash: thSlice, role: .sender)
            let paddedAuth = Data([0x01, 0x02]) + authMsg
            check(
                P2PCrypto.verifyAuthMessage(authKey: keySlice, transcriptHash: thSlice, expectedRole: .sender, message: paddedAuth[2..<paddedAuth.endIndex]),
                "L5: verifyAuthMessage безопасно работает с Data slice (startIndex > 0)"
            )
            _ = authRaw

            // L6: downdone://share?base=javascript://127.0.0.1 ignores non-http/https base
            let sidStr6 = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let secStr6 = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let weirdDeep = URL(string: "downdone://share?id=\(sidStr6)&base=javascript://127.0.0.1#\(secStr6)")!
            let parsedDeep = try P2PShareLink.parse(weirdDeep, allowLoopback: true)
            check(
                parsedDeep.baseURL.scheme == "https" || parsedDeep.baseURL.scheme == "http",
                "L6: downdone://share отклоняет не-http(s) base-параметр"
            )

            // L1: Premature TRANSFER_COMPLETE_ACK before any file was sent MUST be rejected
            let l1File = testRoot.appendingPathComponent("l1-premature.bin")
            try P2PCrypto.randomBytes(count: 4096).write(to: l1File)
            let l1Prepared = try P2PFileManifestBuilder.build(from: [l1File])
            let l1Pair = InMemoryP2PTransport.makePair()
            let l1Sid = P2PCrypto.randomBytes(count: 16)
            let l1Sec = P2PCrypto.randomBytes(count: 32)
            let l1Res = P2PCrypto.randomBytes(count: 32)
            let l1CompleteCalled = AtomicBool()
            let l1Sender = P2PSenderProtocolSession(
                preparedShare: l1Prepared,
                sessionIdBytes: l1Sid,
                secretBytes: l1Sec,
                resumeTokenBytes: l1Res,
                mode: P2PWire.modeInitial,
                transport: l1Pair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in },
                    onAuthRejected: {},
                    onTransferStarted: {},
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in l1CompleteCalled.set(true) }
                )
            )
            try l1Pair.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            let l1Offer = l1Pair.sender.localSDP!
            try l1Pair.receiver.setRemoteDescription(sdp: l1Offer, type: "offer")
            let l1Answer = l1Pair.receiver.localSDP!
            try l1Pair.sender.setRemoteDescription(sdp: l1Answer, type: "answer")
            try await l1Sender.handleTransportOpen()
            var l1Iter = l1Pair.receiver.events.makeAsyncIterator()
            var l1HelloSData: Data?
            while let ev = await l1Iter.next() {
                if case .dataChannelMessage(let d) = ev { l1HelloSData = d; break }
            }
            let l1HelloS = try P2PCrypto.decodeHello(l1HelloSData!, expectedType: P2PWire.msgHelloSender)
            let l1RKP = P2PCrypto.generateEphemeralKeyPair()
            let l1RNonce = P2PCrypto.randomBytes(count: 32)
            let l1TH = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: l1Sid,
                mode: P2PWire.modeInitial,
                fpSender: try P2PCrypto.extractDtlsFingerprint(sdp: l1Offer),
                fpReceiver: try P2PCrypto.extractDtlsFingerprint(sdp: l1Answer),
                pubSender: l1HelloS.publicKeyBytes,
                pubReceiver: l1RKP.publicKeyBytes,
                nonceSender: l1HelloS.nonce,
                nonceReceiver: l1RNonce
            )
            let l1RKeys = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: l1Sid,
                secretBytes: l1Sec,
                localPrivateKey: l1RKP.privateKey,
                remotePublicKeyBytes: l1HelloS.publicKeyBytes,
                transcriptHash: l1TH
            )
            let l1RCipher = try P2PSessionCipher(sessionKey: l1RKeys.sessionKey, sessionIdBytes: l1Sid, localRole: .receiver, epoch: 0)
            try await l1Sender.handleIncomingMessage(try P2PCrypto.encodeHello(type: P2PWire.msgHelloReceiver, mode: P2PWire.modeInitial, publicKeyBytes: l1RKP.publicKeyBytes, nonce: l1RNonce))
            try await l1Sender.handleIncomingMessage(P2PCrypto.computeAuthMessage(authKey: l1RKeys.authKey, transcriptHash: l1TH, role: .receiver))
            // Send premature TRANSFER_COMPLETE_ACK without ever requesting/receiving file 0!
            let prematureAck = P2PTransferCompleteAckPayload(
                mode: "disk_saved",
                verifiedFiles: [P2PVerifiedFile(fileId: 0, size: 4096, sha256: String(repeating: "a", count: 64))]
            )
            let prematureFrame = try l1RCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerTransferCompleteAck, payload: prematureAck))
            var prematureRejected = false
            do {
                try await l1Sender.handleIncomingMessage(prematureFrame)
            } catch {
                prematureRejected = true
            }
            check(prematureRejected && !l1CompleteCalled.get(), "L1: преждевременный TRANSFER_COMPLETE_ACK до передачи файлов отклонён")
            l1Pair.sender.close()
            l1Pair.receiver.close()

            // H1 + M4 + L4: P2P mid-transfer failure -> retry(jobID:) reuses SAME UUID,
            // works even with transientSourceURL == nil (post-restart), updates delivered path,
            // forbids redownload, cleans p2p-resume/ on removeJob and Pause->Cancel!
            let h1ResumeDir = testRoot.appendingPathComponent("h1-p2p-resume", isDirectory: true)
            let h1ResumeStore = P2PResumeStore(baseDirectory: h1ResumeDir)
            let h1HistoryURL = testRoot.appendingPathComponent("h1-history.json")
            let h1DeliveredURL = testRoot.appendingPathComponent("real-delivered.bin")
            try Data("delivered-content".utf8).write(to: h1DeliveredURL)

            let h1Engine = MockResumableP2PEngine(resumeStore: h1ResumeStore, deliveredURL: h1DeliveredURL)
            let h1Manager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: h1HistoryURL),
                p2pEngine: h1Engine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let h1Sid = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let h1Sec = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let h1Req = DownloadRequest(
                accountID: "p2p",
                remoteName: "",
                providerID: .p2pShare,
                engineID: .p2pShare,
                resourceType: .file,
                sourcePath: "https://dd.denbych.com/s/\(h1Sid)",
                name: "Прямая передача DownDone",
                isDirectory: false,
                expectedSize: nil,
                destinationURL: testRoot.appendingPathComponent("Прямая передача (h1)"),
                allowOverwrite: false,
                metadata: ["p2pShare": "true"],
                transientSourceURL: URL(string: "https://dd.denbych.com/s/\(h1Sid)#\(h1Sec)")!
            )

            // Attempt 1 fails mid-transfer after saving 0600 resume state
            let h1ID = h1Manager.enqueue([h1Req])[0]
            let failedFirst = await waitUntil11C(timeout: 5) {
                h1Manager.jobs.first { $0.id == h1ID }?.status == .failed
            }
            check(failedFirst, "H1: 1-я попытка P2P завершилась .failed после сохранения 0600 resume state")
            check(h1ResumeStore.load(jobID: h1ID) != nil, "H1: p2p-resume/<jobID>.json существует после разрыва")
            check(h1Manager.canRetry(h1Manager.jobs.first { $0.id == h1ID }!), "H1: canRetry == true для .failed P2P с resume state")

            // Simulate app restart (reload history -> transientSourceURL == nil, status remains .failed)
            let restartedManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: h1HistoryURL),
                p2pEngine: h1Engine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let reloadedJob = restartedManager.jobs.first { $0.id == h1ID }!
            check(reloadedJob.transientSourceURL == nil, "H1: после перезапуска transientSourceURL == nil")
            check(restartedManager.canRetry(reloadedJob), "H1: после перезапуска canRetry == true благодаря p2p-resume/<jobID>.json")

            // Retry MUST reuse SAME UUID, preserve allowOverwrite=false and bytesDownloaded, and complete with mode=resume!
            let retriedID = restartedManager.retry(jobID: h1ID)
            check(retriedID == h1ID, "H1: retry(jobID:) для .p2pShare сохраняет ТОТ ЖЕ UUID")
            check(restartedManager.jobs.count == 1, "H1: retry не создал дубликат задания")
            let resumedDone = await waitUntil11C(timeout: 5) {
                restartedManager.jobs.first { $0.id == h1ID }?.status == .completed
            }
            check(resumedDone, "H1: повторное возобновление P2P с тем же UUID завершилось .completed")
            check(h1Engine.resumedWithSameID, "H1: движок получил mode=resume по тому же jobID")
            let completedJob = restartedManager.jobs.first { $0.id == h1ID }!
            check(!completedJob.allowOverwrite, "H1: allowOverwrite=false сохранён при retry")
            check(completedJob.destinationURL == h1DeliveredURL && completedJob.name == h1DeliveredURL.lastPathComponent, "L4: итоговый destinationURL и name обновлены для «Показать в Finder»")
            check(!restartedManager.canRedownload(completedJob) && restartedManager.redownload(jobID: h1ID) == nil, "L4: redownload запрещён для завершённой одноразовой P2P-ссылки")

            // H1 cleanup on removeJob: create another failed P2P job with resume state, then removeJob -> file deleted!
            h1Engine.forceFailAll = true
            let cleanupID = restartedManager.enqueue([
                DownloadRequest(
                    accountID: "p2p",
                    remoteName: "",
                    providerID: .p2pShare,
                    engineID: .p2pShare,
                    resourceType: .file,
                    sourcePath: "https://dd.denbych.com/s/\(h1Sid)2",
                    name: "cleanup.bin",
                    isDirectory: false,
                    expectedSize: nil,
                    destinationURL: testRoot.appendingPathComponent("cleanup-p2p.bin"),
                    allowOverwrite: false,
                    transientSourceURL: URL(string: "https://dd.denbych.com/s/\(h1Sid)#\(h1Sec)")!
                )
            ])[0]
            _ = await waitUntil11C(timeout: 5) {
                restartedManager.jobs.first { $0.id == cleanupID }?.status == .failed
            }
            check(FileManager.default.fileExists(atPath: h1ResumeStore.stateFileURL(for: cleanupID).path), "H1 cleanup: resume-файл создан перед removeJob")
            check(restartedManager.removeJob(jobID: cleanupID), "H1 cleanup: removeJob удалил .failed P2P-задание")
            check(!FileManager.default.fileExists(atPath: h1ResumeStore.stateFileURL(for: cleanupID).path), "H1 cleanup: removeJob немедленно удалил p2p-resume/<jobID>.json")
            check(!FileManager.default.fileExists(atPath: h1ResumeStore.stagingDirectory(for: cleanupID).path), "H1 cleanup: removeJob удалил staging")

            // M4: Pause-then-Cancel race MUST delete p2p-resume/<jobID>.json and staging!
            h1Engine.forceFailAll = false
            h1Engine.holdForPauseCancelRace = true
            let raceID = restartedManager.enqueue([
                DownloadRequest(
                    accountID: "p2p",
                    remoteName: "",
                    providerID: .p2pShare,
                    engineID: .p2pShare,
                    resourceType: .file,
                    sourcePath: "https://dd.denbych.com/s/\(h1Sid)3",
                    name: "race-p2p.bin",
                    isDirectory: false,
                    expectedSize: nil,
                    destinationURL: testRoot.appendingPathComponent("race-p2p.bin"),
                    allowOverwrite: false,
                    transientSourceURL: URL(string: "https://dd.denbych.com/s/\(h1Sid)#\(h1Sec)")!
                )
            ])[0]
            _ = await waitUntil11C(timeout: 5) {
                restartedManager.jobs.first { $0.id == raceID }?.status == .downloading
            }
            let pauseT = Task { @MainActor in await restartedManager.pause(jobID: raceID) }
            _ = await waitUntil11C(timeout: 5) { h1Engine.didEnterPause }
            let cancelT = Task { @MainActor in await restartedManager.cancel(jobID: raceID) }
            try? await Task.sleep(nanoseconds: 50_000_000)
            h1Engine.releasePause()
            await pauseT.value
            await cancelT.value
            check(restartedManager.jobs.first { $0.id == raceID }?.status == .cancelled, "M4: гонка Pause→Cancel завершает P2P-задание как .cancelled")
            check(!FileManager.default.fileExists(atPath: h1ResumeStore.stateFileURL(for: raceID).path), "M4: гонка Pause→Cancel немедленно удалила p2p-resume/<jobID>.json")

            // LAN vs Direct P2P ICE route classification
            check(
                P2PTransportRoute.classify(
                    localCandidate: "a=candidate:1 1 UDP 2130706431 192.168.1.10 54321 typ host",
                    remoteCandidate: "candidate:2 1 udp 2130706431 192.168.1.25 51234 typ host"
                ) == .lan,
                "Route: оба host-кандидата → .lan"
            )
            check(
                P2PTransportRoute.classify(
                    localCandidate: "candidate:1 1 udp 2130706431 10.0.0.5 54321 typ host",
                    remoteCandidate: "candidate:3 1 udp 1853824767 10.0.0.8 51234 typ prflx raddr 0.0.0.0 rport 0"
                ) == .lan,
                "Route: host + приватный prflx в LAN → .lan"
            )
            check(
                P2PTransportRoute.classify(
                    localCandidate: "candidate:1 1 udp 2130706431 192.168.1.10 54321 typ host",
                    remoteCandidate: "candidate:4 1 udp 1694498815 93.184.216.34 51234 typ srflx raddr 192.168.1.25 rport 51234"
                ) == .directInternet,
                "Route: host + публичный srflx → .directInternet"
            )
            check(
                P2PTransportRoute.classify(
                    localCandidate: "candidate:5 1 udp 1694498815 1.1.1.1 54321 typ srflx raddr 192.168.1.10 rport 54321",
                    remoteCandidate: "candidate:6 1 udp 1694498815 8.8.8.8 51234 typ srflx raddr 192.168.1.25 rport 51234"
                ) == .directInternet,
                "Route: оба srflx → .directInternet"
            )
            check(
                P2PTransportRoute.classify(localCandidate: "", remoteCandidate: "") == nil,
                "Route: пустые кандидаты → nil"
            )
        } catch {
            check(false, "Регрессионный тест Security & QA упал: \(error.localizedDescription)")
        }

        // MARK: - 10. Graceful Termination / Reboot Preservation (DownloadManager + P2PDownloadEngine)

        print("— 10. Завершение / перезагрузка Mac: сохранение p2p-resume, .staging и статуса для восстановления")
        do {
            let termDir = testRoot.appendingPathComponent("term-p2p-resume", isDirectory: true)
            let termStore = P2PResumeStore(baseDirectory: termDir)
            let termHistoryURL = testRoot.appendingPathComponent("term-history.json")
            let termDeliveredURL = testRoot.appendingPathComponent("term-delivered.bin")
            try Data("term-delivered-content".utf8).write(to: termDeliveredURL)

            // 10a. DownloadManager.shutdownForTermination() with active + queued P2P jobs
            let termMock = MockResumableP2PEngine(resumeStore: termStore, deliveredURL: termDeliveredURL)
            termMock.holdForTermination = true
            let termManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: termHistoryURL),
                p2pEngine: termMock,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )

            let termSid = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let termSec = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let termReq1 = DownloadRequest(
                accountID: "p2p",
                remoteName: "",
                providerID: .p2pShare,
                engineID: .p2pShare,
                resourceType: .file,
                sourcePath: "https://dd.denbych.com/s/\(termSid)-1",
                name: "term-active.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: testRoot.appendingPathComponent("term-active.bin"),
                allowOverwrite: false,
                metadata: ["p2pShare": "true"],
                transientSourceURL: URL(string: "https://dd.denbych.com/s/\(termSid)-1#\(termSec)")!
            )
            let termReq2 = DownloadRequest(
                accountID: "p2p",
                remoteName: "",
                providerID: .p2pShare,
                engineID: .p2pShare,
                resourceType: .file,
                sourcePath: "https://dd.denbych.com/s/\(termSid)-2",
                name: "term-queued.bin",
                isDirectory: false,
                expectedSize: 1000,
                destinationURL: testRoot.appendingPathComponent("term-queued.bin"),
                allowOverwrite: false,
                metadata: ["p2pShare": "true"],
                transientSourceURL: URL(string: "https://dd.denbych.com/s/\(termSid)-2#\(termSec)")!
            )

            let termIDs = termManager.enqueue([termReq1, termReq2])
            let activeID = termIDs[0]
            let queuedID = termIDs[1]
            let started = await waitUntil11C(timeout: 5) {
                termManager.jobs.first { $0.id == activeID }?.status == .downloading
                    && termStore.load(jobID: activeID) != nil
            }
            check(started, "Termination: активная P2P-загрузка стартовала и сохранила p2p-resume/<jobID>.json")
            let stagingPart = termStore.stagingDirectory(for: activeID).appendingPathComponent("term-active.bin")
            check(FileManager.default.fileExists(atPath: stagingPart.path), "Termination: файл в .staging существует до выхода")

            await termManager.shutdownForTermination()
            try? await Task.sleep(nanoseconds: 100_000_000)

            check(termMock.didPrepareForTermination, "Termination: shutdownForTermination вызвал prepareForTermination() на движке")
            check(
                FileManager.default.fileExists(atPath: termStore.stateFileURL(for: activeID).path),
                "Termination: p2p-resume/<jobID>.json сохранён после shutdownForTermination"
            )
            check(
                FileManager.default.fileExists(atPath: stagingPart.path),
                "Termination: .staging сохранён после shutdownForTermination"
            )
            check(
                termManager.jobs.first { $0.id == activeID }?.status == .downloading
                    && termManager.jobs.first { $0.id == queuedID }?.status == .queued,
                "Termination: активные и ожидающие задания в памяти не перезаписаны как .cancelled"
            )

            let rawHistoryText = try String(contentsOf: termHistoryURL, encoding: .utf8)
            check(
                !rawHistoryText.contains("\"cancelled\""),
                "Termination: download-history.json не перезаписан статусом .cancelled"
            )

            // Reload from DownloadHistoryStore (simulates relaunch after Mac reboot / Quit)
            termMock.holdForTermination = false
            termMock.resetForRelaunch()
            let relaunchedManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: termHistoryURL),
                p2pEngine: termMock,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let reloadedActive = relaunchedManager.jobs.first { $0.id == activeID }
            let reloadedQueued = relaunchedManager.jobs.first { $0.id == queuedID }
            check(
                reloadedActive?.status == .paused && reloadedQueued?.status == .interrupted,
                "Termination: recoverable P2P job with p2p-resume becomes .paused after relaunch while unstarted queued job becomes .interrupted"
            )
            check(
                FileManager.default.fileExists(atPath: termStore.stateFileURL(for: activeID).path),
                "Termination: p2p-resume/<jobID>.json is preserved after relaunch"
            )
            relaunchedManager.resume(jobID: activeID)
            check(
                relaunchedManager.jobs.filter { $0.id == activeID }.count == 1,
                "Termination: resume keeps the same jobID for P2P resume"
            )
            let completedAfterReboot = await waitUntil11C(timeout: 5) {
                relaunchedManager.jobs.first { $0.id == activeID }?.status == .completed
            }
            check(
                completedAfterReboot && termMock.resumedWithSameID,
                "Termination: resume after relaunch completes P2P transfer with the same UUID"
            )

            // 10b. Real P2PDownloadEngine termination preservation (prepareForTermination + cancelQueued + shutdownForTermination)
            let realResumeDir = testRoot.appendingPathComponent("real-term-p2p-resume", isDirectory: true)
            let realResumeStore = P2PResumeStore(baseDirectory: realResumeDir)
            let realHistoryURL = testRoot.appendingPathComponent("real-term-history.json")
            let realJobID = UUID()
            let realStaging = realResumeStore.stagingDirectory(for: realJobID)
            try SecureFiles.ensurePrivateDirectory(realStaging)
            let realPart = realStaging.appendingPathComponent("movie.bin")
            try Data("partial-movie-data".utf8).write(to: realPart)

            let realState = P2PReceiverResumeState(
                jobID: realJobID,
                sessionId: P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16)),
                baseURLString: "http://127.0.0.1:1",
                secretString: P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32)),
                resumeTokenHex: P2PCrypto.bytesToHex(P2PCrypto.randomBytes(count: 32)),
                manifest: P2PManifest(
                    shareName: "movie.bin",
                    totalSize: 1024,
                    isMultiFile: false,
                    files: [P2PFileEntry(id: 0, relPath: "movie.bin", size: 1024)]
                ),
                currentFileIndex: 0,
                currentFileOffset: 18,
                completedFiles: [],
                stagingRootPath: realStaging.path,
                destinationDirectoryPath: testRoot.path,
                allowOverwrite: false,
                expiresAt: Date().addingTimeInterval(3600)
            )
            try realResumeStore.save(realState)

            let realEngine = P2PDownloadEngine(
                resumeStore: realResumeStore,
                allowLoopback: true
            )
            let realJob = DownloadJob(
                id: realJobID,
                accountID: "p2p",
                remoteName: "",
                providerID: .p2pShare,
                engineID: .p2pShare,
                sourcePath: "https://dd.denbych.com/s/real-term",
                name: "movie.bin",
                isDirectory: false,
                destinationURL: testRoot.appendingPathComponent("movie.bin"),
                expectedSize: 1024,
                allowOverwrite: false
            )
            let realManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: realHistoryURL),
                p2pEngine: realEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            await realManager.shutdownForTermination()
            await realEngine.cancelQueued(job: realJob)
            check(
                FileManager.default.fileExists(atPath: realResumeStore.stateFileURL(for: realJobID).path)
                    && FileManager.default.fileExists(atPath: realPart.path),
                "Termination (real P2PDownloadEngine): prepareForTermination + cancelQueued НЕ удаляют p2p-resume и .staging"
            )
        } catch {
            check(false, "Тест graceful termination упал: \(error.localizedDescription)")
        }

        // MARK: - 11. Hardening: Deferred CLAIM (No Bricking) & 512 KiB / 2s Checkpoints

        print("— 11. Hardening: Deferred CLAIM (no link bricking) & 512 KiB / 2s checkpoints")
        do {
            // 11a. Receiver disconnects immediately after MANIFEST (before REQUEST_RANGE) -> onClaimRequired NOT called
            let abortSrc = testRoot.appendingPathComponent("claim-abort-src.bin")
            try P2PCrypto.randomBytes(count: 65_536).write(to: abortSrc)
            let abortPrepared = try P2PFileManifestBuilder.build(from: [abortSrc])
            let abortPair = InMemoryP2PTransport.makePair()
            let abortSid = P2PCrypto.randomBytes(count: 16)
            let abortSecret = P2PCrypto.randomBytes(count: 32)
            let abortResumeTok = P2PCrypto.randomBytes(count: 32)

            let abortClaimCalled = AtomicBool()
            let abortStartedCalled = AtomicBool()
            let abortManifestReceived = AtomicBool()
            let abortTokenLen = AtomicInt()
            let abortSentPostManifestFrame = AtomicBool()

            abortPair.sender.setOutgoingInterceptor { frame in
                if frame.first == P2PWire.msgEncryptedFrame, frame.count >= 13 {
                    let seq = P2PCrypto.readUInt64BE(frame, offset: frame.startIndex + 5)
                    if seq >= 1 {
                        abortSentPostManifestFrame.set(true)
                    }
                }
                return frame
            }

            let abortSender = P2PSenderProtocolSession(
                preparedShare: abortPrepared,
                sessionIdBytes: abortSid,
                secretBytes: abortSecret,
                resumeTokenBytes: abortResumeTok,
                mode: P2PWire.modeInitial,
                transport: abortPair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in abortClaimCalled.set(true) },
                    onAuthRejected: {},
                    onTransferStarted: { abortStartedCalled.set(true) },
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in }
                )
            )
            let abortReceiver = P2PReceiverProtocolSession(
                sessionIdBytes: abortSid,
                secretBytes: abortSecret,
                mode: P2PWire.modeInitial,
                stagingRootURL: testRoot.appendingPathComponent("stg-abort-11a", isDirectory: true),
                transport: abortPair.receiver,
                hooks: P2PReceiverHooks(
                    onManifestReceived: { _, tokenBytes in
                        abortManifestReceived.set(true)
                        abortTokenLen.set(tokenBytes?.count ?? 0)
                        abortPair.receiver.close()
                        throw CancellationError()
                    },
                    onStateCheckpoint: { _, _, _ in },
                    onProgress: { _, _, _ in },
                    onBeforeCompleteAck: { _, _ in }
                )
            )

            do {
                try await pumpPair(pair: abortPair, sender: abortSender, receiver: abortReceiver)
            } catch {
                abortPair.sender.close()
                abortPair.receiver.close()
            }

            check(
                abortManifestReceived.get() && abortTokenLen.get() == 32,
                "Hardening 11a: receiver received MANIFEST with 32-byte resumeToken before disconnect"
            )
            check(
                !abortClaimCalled.get() && !abortStartedCalled.get(),
                "Hardening 11a: onClaimRequired & onTransferStarted NOT called when receiver disconnects after MANIFEST"
            )
            check(
                !abortSentPostManifestFrame.get(),
                "Hardening 11a: sender sent neither RANGE_ACK nor chunks after MANIFEST-only disconnect"
            )

            // 11b. Unwritable P2PResumeStore fails inside onManifestReceived -> REQUEST_RANGE never sent & link not claimed
            let blockedFile = testRoot.appendingPathComponent("blocked-resume-dir-file")
            try Data("not-a-directory".utf8).write(to: blockedFile)
            let blockedResumeStore = P2PResumeStore(baseDirectory: blockedFile)
            let blockedPair = InMemoryP2PTransport.makePair()
            let blockedClaimCalled = AtomicBool()
            let blockedSaveFailed = AtomicBool()
            let blockedPostManifestSent = AtomicBool()

            blockedPair.sender.setOutgoingInterceptor { frame in
                if frame.first == P2PWire.msgEncryptedFrame, frame.count >= 13 {
                    let seq = P2PCrypto.readUInt64BE(frame, offset: frame.startIndex + 5)
                    if seq >= 1 {
                        blockedPostManifestSent.set(true)
                    }
                }
                return frame
            }

            let blockedSender = P2PSenderProtocolSession(
                preparedShare: abortPrepared,
                sessionIdBytes: abortSid,
                secretBytes: abortSecret,
                resumeTokenBytes: abortResumeTok,
                mode: P2PWire.modeInitial,
                transport: blockedPair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in blockedClaimCalled.set(true) },
                    onAuthRejected: {},
                    onTransferStarted: {},
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in }
                )
            )
            let blockedReceiver = P2PReceiverProtocolSession(
                sessionIdBytes: abortSid,
                secretBytes: abortSecret,
                mode: P2PWire.modeInitial,
                stagingRootURL: testRoot.appendingPathComponent("stg-blocked-11b", isDirectory: true),
                transport: blockedPair.receiver,
                hooks: P2PReceiverHooks(
                    onManifestReceived: { manifest, tokenBytes in
                        let st = P2PReceiverResumeState(
                            jobID: UUID(),
                            sessionId: P2PCrypto.base64UrlEncode(abortSid),
                            baseURLString: "https://dd.denbych.com",
                            secretString: P2PCrypto.base64UrlEncode(abortSecret),
                            resumeTokenHex: P2PCrypto.bytesToHex(tokenBytes ?? Data()),
                            manifest: manifest,
                            currentFileIndex: 0,
                            currentFileOffset: 0,
                            completedFiles: [],
                            stagingRootPath: testRoot.path,
                            destinationDirectoryPath: testRoot.path,
                            allowOverwrite: false,
                            expiresAt: Date().addingTimeInterval(3600)
                        )
                        do {
                            try blockedResumeStore.save(st)
                        } catch {
                            blockedSaveFailed.set(true)
                            blockedPair.receiver.close()
                            throw error
                        }
                    },
                    onStateCheckpoint: { _, _, _ in },
                    onProgress: { _, _, _ in },
                    onBeforeCompleteAck: { _, _ in }
                )
            )
            do {
                try await pumpPair(pair: blockedPair, sender: blockedSender, receiver: blockedReceiver)
            } catch {
                blockedPair.sender.close()
                blockedPair.receiver.close()
            }
            check(
                blockedSaveFailed.get() && !blockedClaimCalled.get() && !blockedPostManifestSent.get(),
                "Hardening 11b: resumeStore.save failure aborts before REQUEST_RANGE and does not claim link"
            )

            // 11c. Full transfer: onClaimRequired fires strictly AFTER MANIFEST and strictly BEFORE RANGE_ACK / first CHUNK
            let orderSrc = testRoot.appendingPathComponent("claim-order-src.bin")
            let orderData = P2PCrypto.randomBytes(count: 256_000)
            try orderData.write(to: orderSrc)
            let orderPrepared = try P2PFileManifestBuilder.build(from: [orderSrc])
            let orderPair = InMemoryP2PTransport.makePair()
            let orderSid = P2PCrypto.randomBytes(count: 16)
            let orderSecret = P2PCrypto.randomBytes(count: 32)
            let orderResumeTok = P2PCrypto.randomBytes(count: 32)
            let orderLog = EventLog()

            orderPair.sender.setOutgoingInterceptor { frame in
                if frame.first == P2PWire.msgEncryptedFrame, frame.count >= 13 {
                    let seq = P2PCrypto.readUInt64BE(frame, offset: frame.startIndex + 5)
                    if seq == 0 {
                        orderLog.append("wire:send_manifest")
                    } else if seq == 1 {
                        orderLog.append("wire:send_range_ack")
                    } else if seq == 2 {
                        orderLog.append("wire:send_first_chunk")
                    }
                }
                return frame
            }

            let orderOutDir = testRoot.appendingPathComponent("out-order-11c", isDirectory: true)
            let orderStaging = testRoot.appendingPathComponent("stg-order-11c", isDirectory: true)

            let orderSender = P2PSenderProtocolSession(
                preparedShare: orderPrepared,
                sessionIdBytes: orderSid,
                secretBytes: orderSecret,
                resumeTokenBytes: orderResumeTok,
                mode: P2PWire.modeInitial,
                transport: orderPair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in orderLog.append("hook:claim") },
                    onAuthRejected: {},
                    onTransferStarted: { orderLog.append("hook:started") },
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in orderLog.append("hook:complete") }
                )
            )
            let orderReceiver = P2PReceiverProtocolSession(
                sessionIdBytes: orderSid,
                secretBytes: orderSecret,
                mode: P2PWire.modeInitial,
                stagingRootURL: orderStaging,
                transport: orderPair.receiver,
                hooks: P2PReceiverHooks(
                    onManifestReceived: { _, _ in orderLog.append("hook:receiver_manifest") },
                    onStateCheckpoint: { _, _, _ in },
                    onProgress: { _, _, _ in },
                    onBeforeCompleteAck: { manifest, _ in
                        _ = try P2PDownloadEngine.finalizeDeliveredFiles(
                            manifest: manifest,
                            stagingRootURL: orderStaging,
                            destinationDirectory: orderOutDir,
                            allowOverwrite: false
                        )
                    }
                )
            )

            try await pumpPair(pair: orderPair, sender: orderSender, receiver: orderReceiver)
            let events = orderLog.snapshot()
            let iSendManifest = events.firstIndex(of: "wire:send_manifest")
            let iRecvManifest = events.firstIndex(of: "hook:receiver_manifest")
            let iClaim = events.firstIndex(of: "hook:claim")
            let iStarted = events.firstIndex(of: "hook:started")
            let iRangeAck = events.firstIndex(of: "wire:send_range_ack")
            let iFirstChunk = events.firstIndex(of: "wire:send_first_chunk")
            let iComplete = events.firstIndex(of: "hook:complete")

            let strictOrderOK: Bool = {
                guard let i0 = iSendManifest,
                      let i1 = iRecvManifest,
                      let i2 = iClaim,
                      let i3 = iStarted,
                      let i4 = iRangeAck,
                      let i5 = iFirstChunk,
                      let i6 = iComplete else {
                    return false
                }
                return i0 < i1 && i1 < i2 && i2 < i3 && i3 < i4 && i4 < i5 && i5 < i6
            }()
            check(
                strictOrderOK && events.filter({ $0 == "hook:claim" }).count == 1,
                "Hardening 11c: strict order MANIFEST -> receiver_manifest -> CLAIM -> TRANSFER_STARTED -> RANGE_ACK -> CHUNK -> COMPLETE"
            )
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: orderOutDir.appendingPathComponent("claim-order-src.bin"))
                    == P2PCrypto.bytesToHex(Data(SHA256.hash(data: orderData))),
                "Hardening 11c: delivered file SHA-256 matches"
            )

            // 11d. 0-file share in modeInitial claims on TRANSFER_COMPLETE_ACK
            let emptyShare = P2PPreparedShare(
                manifest: P2PManifest(shareName: "EmptyShare", totalSize: 0, isMultiFile: true, files: []),
                filesById: [:],
                orderedSnapshots: []
            )
            let emptyPair = InMemoryP2PTransport.makePair()
            let emptySid = P2PCrypto.randomBytes(count: 16)
            let emptySecret = P2PCrypto.randomBytes(count: 32)
            let emptyResumeTok = P2PCrypto.randomBytes(count: 32)
            let emptyLog = EventLog()

            let emptySender = P2PSenderProtocolSession(
                preparedShare: emptyShare,
                sessionIdBytes: emptySid,
                secretBytes: emptySecret,
                resumeTokenBytes: emptyResumeTok,
                mode: P2PWire.modeInitial,
                transport: emptyPair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in emptyLog.append("claim") },
                    onAuthRejected: {},
                    onTransferStarted: { emptyLog.append("started") },
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in emptyLog.append("complete") }
                )
            )
            try emptyPair.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            let emptyOffer = emptyPair.sender.localSDP!
            try emptyPair.receiver.setRemoteDescription(sdp: emptyOffer, type: "offer")
            let emptyAnswer = emptyPair.receiver.localSDP!
            try emptyPair.sender.setRemoteDescription(sdp: emptyAnswer, type: "answer")
            try await emptySender.handleTransportOpen()
            var emptyIter = emptyPair.receiver.events.makeAsyncIterator()
            var emptyHelloData: Data?
            while let ev = await emptyIter.next() {
                if case .dataChannelMessage(let d) = ev { emptyHelloData = d; break }
            }
            let emptyHelloS = try P2PCrypto.decodeHello(emptyHelloData!, expectedType: P2PWire.msgHelloSender)
            let emptyRKP = P2PCrypto.generateEphemeralKeyPair()
            let emptyRNonce = P2PCrypto.randomBytes(count: 32)
            let emptyTH = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: emptySid,
                mode: P2PWire.modeInitial,
                fpSender: try P2PCrypto.extractDtlsFingerprint(sdp: emptyOffer),
                fpReceiver: try P2PCrypto.extractDtlsFingerprint(sdp: emptyAnswer),
                pubSender: emptyHelloS.publicKeyBytes,
                pubReceiver: emptyRKP.publicKeyBytes,
                nonceSender: emptyHelloS.nonce,
                nonceReceiver: emptyRNonce
            )
            let emptyRKeys = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: emptySid,
                secretBytes: emptySecret,
                localPrivateKey: emptyRKP.privateKey,
                remotePublicKeyBytes: emptyHelloS.publicKeyBytes,
                transcriptHash: emptyTH
            )
            let emptyRCipher = try P2PSessionCipher(sessionKey: emptyRKeys.sessionKey, sessionIdBytes: emptySid, localRole: .receiver, epoch: 0)
            try await emptySender.handleIncomingMessage(try P2PCrypto.encodeHello(type: P2PWire.msgHelloReceiver, mode: P2PWire.modeInitial, publicKeyBytes: emptyRKP.publicKeyBytes, nonce: emptyRNonce))
            try await emptySender.handleIncomingMessage(P2PCrypto.computeAuthMessage(authKey: emptyRKeys.authKey, transcriptHash: emptyTH, role: .receiver))
            check(emptyLog.snapshot().isEmpty, "Hardening 11d: 0-file share stays unclaimed after MANIFEST")
            let emptyAck = P2PTransferCompleteAckPayload(mode: "disk_saved", verifiedFiles: [])
            let emptyAckFrame = try emptyRCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerTransferCompleteAck, payload: emptyAck))
            try await emptySender.handleIncomingMessage(emptyAckFrame)
            let emptyCompleted = await emptySender.isCompleted()
            check(
                emptyLog.snapshot() == ["claim", "started", "complete"] && emptyCompleted,
                "Hardening 11d: 0-file share triggers CLAIM -> TRANSFER_STARTED -> COMPLETE on TRANSFER_COMPLETE_ACK"
            )
            emptyPair.sender.close()
            emptyPair.receiver.close()

            // 11e. Tighter receiver checkpoints: 512 KiB interval (1.5 MiB transfer) and 2.0s time interval
            check(
                P2PReceiverProtocolSession.checkpointIntervalBytes == 512 * 1024
                    && P2PReceiverProtocolSession.checkpointIntervalSeconds == 2.0,
                "Hardening 11e: checkpoint constants are 512 KiB and 2.0s"
            )

            let cpSize = 1_572_864 // 1.5 MiB
            let cpSrc = testRoot.appendingPathComponent("checkpoint-1.5mib.bin")
            let cpData = P2PCrypto.randomBytes(count: cpSize)
            try cpData.write(to: cpSrc)
            let cpPrepared = try P2PFileManifestBuilder.build(from: [cpSrc])
            let cpPair = InMemoryP2PTransport.makePair()
            let cpSid = P2PCrypto.randomBytes(count: 16)
            let cpSecret = P2PCrypto.randomBytes(count: 32)
            let cpResumeTok = P2PCrypto.randomBytes(count: 32)
            let cpOutDir = testRoot.appendingPathComponent("out-cp-11e", isDirectory: true)
            let cpStaging = testRoot.appendingPathComponent("stg-cp-11e", isDirectory: true)
            let cpRecorder = CheckpointRecorder()

            let cpSender = P2PSenderProtocolSession(
                preparedShare: cpPrepared,
                sessionIdBytes: cpSid,
                secretBytes: cpSecret,
                resumeTokenBytes: cpResumeTok,
                mode: P2PWire.modeInitial,
                transport: cpPair.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in },
                    onAuthRejected: {},
                    onTransferStarted: {},
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in }
                )
            )
            let cpReceiver = P2PReceiverProtocolSession(
                sessionIdBytes: cpSid,
                secretBytes: cpSecret,
                mode: P2PWire.modeInitial,
                stagingRootURL: cpStaging,
                transport: cpPair.receiver,
                hooks: P2PReceiverHooks(
                    onManifestReceived: { _, _ in },
                    onStateCheckpoint: { fileIndex, offset, completed in
                        cpRecorder.record(fileIndex: fileIndex, offset: offset, completedCount: completed.count)
                    },
                    onProgress: { _, _, _ in },
                    onBeforeCompleteAck: { manifest, _ in
                        _ = try P2PDownloadEngine.finalizeDeliveredFiles(
                            manifest: manifest,
                            stagingRootURL: cpStaging,
                            destinationDirectory: cpOutDir,
                            allowOverwrite: false
                        )
                    }
                )
            )
            try await pumpPair(pair: cpPair, sender: cpSender, receiver: cpReceiver)
            let cpSnapshots = cpRecorder.snapshot()
            let midFileCheckpoints = cpSnapshots.filter { $0.fileIndex == 0 && $0.offset > 0 }
            check(
                midFileCheckpoints.count >= 2,
                "Hardening 11e: 1.5 MiB transfer triggers >= 2 mid-file checkpoints before FILE_COMPLETE (got \(midFileCheckpoints.count))"
            )
            check(
                midFileCheckpoints.map(\.offset).prefix(2) == [524_288, 1_048_576],
                "Hardening 11e: first two mid-file checkpoints fire at 512 KiB and 1024 KiB"
            )
            check(
                cpSnapshots.last.map { $0.fileIndex == 1 && $0.offset == 0 && $0.completedCount == 1 } == true,
                "Hardening 11e: final FILE_COMPLETE checkpoint recorded at (1, 0, completed=1)"
            )
            check(
                try P2PFileManifestBuilder.computeFileSHA256(fileURL: cpOutDir.appendingPathComponent("checkpoint-1.5mib.bin"))
                    == P2PCrypto.bytesToHex(Data(SHA256.hash(data: cpData))),
                "Hardening 11e: 1.5 MiB transfer SHA-256 matches"
            )

            // 11f. Time-based 2.0s checkpoint trigger on small 128 KiB file (< 512 KiB)
            let timeData = P2PCrypto.randomBytes(count: 131_072) // 128 KiB = 2 x 64 KiB
            let timeHash = P2PCrypto.bytesToHex(Data(SHA256.hash(data: timeData)))
            let timePair = InMemoryP2PTransport.makePair()
            let timeSid = P2PCrypto.randomBytes(count: 16)
            let timeSecret = P2PCrypto.randomBytes(count: 32)
            let timeResumeTok = P2PCrypto.randomBytes(count: 32)
            let timeRecorder = CheckpointRecorder()
            let timeStaging = testRoot.appendingPathComponent("stg-time-11f", isDirectory: true)
            let timeOutDir = testRoot.appendingPathComponent("out-time-11f", isDirectory: true)
            try SecureFiles.ensurePrivateDirectory(timeStaging)

            let timeReceiver = P2PReceiverProtocolSession(
                sessionIdBytes: timeSid,
                secretBytes: timeSecret,
                mode: P2PWire.modeInitial,
                stagingRootURL: timeStaging,
                transport: timePair.receiver,
                hooks: P2PReceiverHooks(
                    onManifestReceived: { _, _ in },
                    onStateCheckpoint: { fileIndex, offset, completed in
                        timeRecorder.record(fileIndex: fileIndex, offset: offset, completedCount: completed.count)
                    },
                    onProgress: { _, _, _ in },
                    onBeforeCompleteAck: { manifest, _ in
                        _ = try P2PDownloadEngine.finalizeDeliveredFiles(
                            manifest: manifest,
                            stagingRootURL: timeStaging,
                            destinationDirectory: timeOutDir,
                            allowOverwrite: false
                        )
                    }
                )
            )

            try timePair.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            let timeOffer = timePair.sender.localSDP!
            try await timeReceiver.setFingerprints(localSDP: nil, remoteSDP: timeOffer)
            try timePair.receiver.setRemoteDescription(sdp: timeOffer, type: "offer")
            let timeAnswer = timePair.receiver.localSDP!
            try timePair.sender.setRemoteDescription(sdp: timeAnswer, type: "answer")
            try await timeReceiver.handleTransportOpen()

            var timeSenderIter = timePair.sender.events.makeAsyncIterator()
            var helloRData: Data?
            while let ev = await timeSenderIter.next() {
                if case .dataChannelMessage(let d) = ev { helloRData = d; break }
            }
            let helloRMsg = try P2PCrypto.decodeHello(helloRData!, expectedType: P2PWire.msgHelloReceiver)
            let timeSKP = P2PCrypto.generateEphemeralKeyPair()
            let timeSNonce = P2PCrypto.randomBytes(count: 32)
            let timeTH = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: timeSid,
                mode: P2PWire.modeInitial,
                fpSender: try P2PCrypto.extractDtlsFingerprint(sdp: timeOffer),
                fpReceiver: try P2PCrypto.extractDtlsFingerprint(sdp: timeAnswer),
                pubSender: timeSKP.publicKeyBytes,
                pubReceiver: helloRMsg.publicKeyBytes,
                nonceSender: timeSNonce,
                nonceReceiver: helloRMsg.nonce
            )
            let timeSKeys = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: timeSid,
                secretBytes: timeSecret,
                localPrivateKey: timeSKP.privateKey,
                remotePublicKeyBytes: helloRMsg.publicKeyBytes,
                transcriptHash: timeTH
            )
            let timeSCipher = try P2PSessionCipher(sessionKey: timeSKeys.sessionKey, sessionIdBytes: timeSid, localRole: .sender, epoch: 0)

            try await timeReceiver.handleIncomingMessage(try P2PCrypto.encodeHello(type: P2PWire.msgHelloSender, mode: P2PWire.modeInitial, publicKeyBytes: timeSKP.publicKeyBytes, nonce: timeSNonce))
            var authRData: Data?
            while let ev = await timeSenderIter.next() {
                if case .dataChannelMessage(let d) = ev { authRData = d; break }
            }
            _ = authRData
            try await timeReceiver.handleIncomingMessage(P2PCrypto.computeAuthMessage(authKey: timeSKeys.authKey, transcriptHash: timeTH, role: .sender))

            let timeManifest = P2PManifest(
                shareName: "timed-128kib.bin",
                totalSize: UInt64(timeData.count),
                isMultiFile: false,
                files: [P2PFileEntry(id: 0, relPath: "timed-128kib.bin", size: UInt64(timeData.count))],
                resumeToken: P2PCrypto.bytesToHex(timeResumeTok)
            )
            try await timeReceiver.handleIncomingMessage(try timeSCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerManifest, payload: timeManifest)))
            var reqRangeData: Data?
            while let ev = await timeSenderIter.next() {
                if case .dataChannelMessage(let d) = ev { reqRangeData = d; break }
            }
            _ = reqRangeData

            let timeRangeAck = P2PRangeAckPayload(fileId: 0, ok: true, reason: nil, acceptedOffset: 0, chunkSize: 65_536)
            try await timeReceiver.handleIncomingMessage(try timeSCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRangeAck, payload: timeRangeAck)))

            let chunk1 = Data(timeData.prefix(65_536))
            try await timeReceiver.handleIncomingMessage(try timeSCipher.encrypt(P2PCrypto.encodeChunkInner(fileId: 0, offset: 0, payload: chunk1)))
            check(
                timeRecorder.snapshot().isEmpty,
                "Hardening 11f: 64 KiB chunk at t=0 does not prematurely trigger checkpoint"
            )

            try await Task.sleep(nanoseconds: 2_100_000_000)

            let chunk2 = Data(timeData.suffix(65_536))
            try await timeReceiver.handleIncomingMessage(try timeSCipher.encrypt(P2PCrypto.encodeChunkInner(fileId: 0, offset: 65_536, payload: chunk2)))
            let afterTimeChunk = timeRecorder.snapshot()
            check(
                afterTimeChunk.count == 1 && afterTimeChunk[0].fileIndex == 0 && afterTimeChunk[0].offset == 131_072,
                "Hardening 11f: 2.0s elapsed triggers mid-file checkpoint at 128 KiB even below 512 KiB"
            )

            let timeComplete = P2PFileCompletePayload(fileId: 0, totalBytes: UInt64(timeData.count), sha256: timeHash)
            try await timeReceiver.handleIncomingMessage(try timeSCipher.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerFileComplete, payload: timeComplete)))
            let timeCompleted = await timeReceiver.isCompleted()
            check(
                timeCompleted
                    && timeRecorder.snapshot().count == 2
                    && (try? P2PFileManifestBuilder.computeFileSHA256(fileURL: timeOutDir.appendingPathComponent("timed-128kib.bin"))) == timeHash,
                "Hardening 11f: timed transfer completes cleanly with SHA-256 verified"
            )
            timePair.sender.close()
            timePair.receiver.close()
        } catch {
            check(false, "Hardening regression suite failed: \(error.localizedDescription)")
        }

        // 13. Этап 3: Витрина файлов по ссылке (100 файлов, выбор 3, миниатюры без claim, resume подмножества, совместимость)
        do {
            let s3Dir = testRoot.appendingPathComponent("stage3-100-files", isDirectory: true)
            let dirCyr = s3Dir.appendingPathComponent("Документы/Отчёт 🚀", isDirectory: true)
            let dirDupA = s3Dir.appendingPathComponent("ПапкаА/Дубликат", isDirectory: true)
            let dirDupB = s3Dir.appendingPathComponent("ПапкаБ/Дубликат", isDirectory: true)
            let dirMisc = s3Dir.appendingPathComponent("Разное", isDirectory: true)
            try FileManager.default.createDirectory(at: dirCyr, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirDupA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirDupB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirMisc, withIntermediateDirectories: true)

            // Создаём настоящее PNG-изображение 512x512 через CoreGraphics/ImageIO
            let imgURL = dirCyr.appendingPathComponent("фото_обложка.png")
            if let ctx = CGContext(
                data: nil,
                width: 512,
                height: 512,
                bitsPerComponent: 8,
                bytesPerRow: 512 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
               let cgImg = {
                   ctx.setFillColor(red: 0.88, green: 0.25, blue: 0.19, alpha: 1.0)
                   ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
                   return ctx.makeImage()
               }(),
               let dest = CGImageDestinationCreateWithURL(imgURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cgImg, nil)
                _ = CGImageDestinationFinalize(dest)
            }

            let cyrTxtURL = dirCyr.appendingPathComponent("заметка.txt")
            try Data("Привет мир 🚀 Кириллица".utf8).write(to: cyrTxtURL)
            let dupAURL = dirDupA.appendingPathComponent("общий.bin")
            try Data((0..<90_000).map { UInt8(($0 * 7) & 0xff) }).write(to: dupAURL)
            let dupBURL = dirDupB.appendingPathComponent("общий.bin")
            try Data((0..<4_096).map { UInt8(($0 * 13) & 0xff) }).write(to: dupBURL)

            for idx in 0..<96 {
                let fURL = dirMisc.appendingPathComponent(String(format: "файл_%03d.dat", idx))
                try Data(repeating: UInt8(idx & 0xff), count: 512 + idx).write(to: fURL)
            }

            let prepared = try P2PFileManifestBuilder.build(from: [s3Dir])
            check(prepared.manifest.files.count == 100, "Stage 3: 100-file manifest built cleanly")
            let imgEntry = prepared.manifest.files.first { $0.relPath.hasSuffix("фото_обложка.png") }
            let txtEntry = prepared.manifest.files.first { $0.relPath.hasSuffix("заметка.txt") }
            let dupAEntry = prepared.manifest.files.first { $0.relPath == "ПапкаА/Дубликат/общий.bin" }
            let dupBEntry = prepared.manifest.files.first { $0.relPath == "ПапкаБ/Дубликат/общий.bin" }
            check(
                imgEntry?.hasThumb == true && txtEntry?.hasThumb == nil,
                "Stage 3: hasThumb marked only on supported image files"
            )

            let selectedIds: [UInt32] = [txtEntry!.id, dupAEntry!.id, dupBEntry!.id]
            let selectedTotal = selectedIds.reduce(UInt64(0)) { $0 + prepared.filesById[$1]!.size }

            let sid = P2PCrypto.randomBytes(count: 16)
            let secret = P2PCrypto.randomBytes(count: 32)
            let resumeTok = P2PCrypto.randomBytes(count: 32)
            let pair1 = InMemoryP2PTransport.makePair()
            let claimFlag = AtomicBool()
            let selectionHookCount = AtomicInt()

            let sender1 = P2PSenderProtocolSession(
                preparedShare: prepared,
                sessionIdBytes: sid,
                secretBytes: secret,
                resumeTokenBytes: resumeTok,
                mode: P2PWire.modeInitial,
                transport: pair1.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in claimFlag.set(true) },
                    onAuthRejected: {},
                    onTransferStarted: {},
                    onProgress: { _, _ in },
                    onSelectionChanged: { count, _ in selectionHookCount.set(count) },
                    onTransferComplete: { _ in }
                )
            )

            try pair1.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            let s3Offer = pair1.sender.localSDP!
            try pair1.receiver.setRemoteDescription(sdp: s3Offer, type: "offer")
            let s3Answer = pair1.receiver.localSDP!
            try pair1.sender.setRemoteDescription(sdp: s3Answer, type: "answer")
            try await sender1.setFingerprints(localSDP: s3Offer, remoteSDP: s3Answer)
            try await sender1.handleTransportOpen()

            var sIter1 = pair1.receiver.events.makeAsyncIterator()
            var sHello1Data: Data?
            while let ev = await sIter1.next() {
                if case .dataChannelMessage(let d) = ev { sHello1Data = d; break }
            }
            let sHello1 = try P2PCrypto.decodeHello(sHello1Data!, expectedType: P2PWire.msgHelloSender)
            let rKP1 = P2PCrypto.generateEphemeralKeyPair()
            let rNonce1 = P2PCrypto.randomBytes(count: 32)
            try await sender1.handleIncomingMessage(
                try P2PCrypto.encodeHello(type: P2PWire.msgHelloReceiver, mode: P2PWire.modeInitial, publicKeyBytes: rKP1.publicKeyBytes, nonce: rNonce1)
            )
            let th1 = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sid,
                mode: P2PWire.modeInitial,
                fpSender: try P2PCrypto.extractDtlsFingerprint(sdp: s3Offer),
                fpReceiver: try P2PCrypto.extractDtlsFingerprint(sdp: s3Answer),
                pubSender: sHello1.publicKeyBytes,
                pubReceiver: rKP1.publicKeyBytes,
                nonceSender: sHello1.nonce,
                nonceReceiver: rNonce1
            )
            let rKeys1 = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeInitial,
                sessionIdBytes: sid,
                secretBytes: secret,
                localPrivateKey: rKP1.privateKey,
                remotePublicKeyBytes: sHello1.publicKeyBytes,
                transcriptHash: th1
            )
            let rCipher1 = try P2PSessionCipher(sessionKey: rKeys1.sessionKey, sessionIdBytes: sid, localRole: .receiver, epoch: 0)
            try await sender1.handleIncomingMessage(P2PCrypto.computeAuthMessage(authKey: rKeys1.authKey, transcriptHash: th1, role: .receiver))

            func nextSenderPlain1() async throws -> Data {
                fatalError("unused")
            }
            @Sendable
            func readPlain1(
                _ iter: inout AsyncStream<P2PTransportEvent>.AsyncIterator,
                _ cipher: P2PSessionCipher
            ) async throws -> Data {
                while let ev = await iter.next() {
                    if case .dataChannelMessage(let d) = ev, d.first == P2PWire.msgEncryptedFrame {
                        return try cipher.decrypt(d)
                    }
                }
                throw P2PShareError.cancelled
            }
            _ = nextSenderPlain1

            let mPlain1 = try await readPlain1(&sIter1, rCipher1)
            let mObj1 = try P2PCrypto.decodeJsonInner(mPlain1, expectedType: P2PWire.innerManifest, as: P2PManifest.self)
            check(
                mObj1.supportsSelection == true && mObj1.supportsThumbnails == true,
                "Stage 3: macOS sender advertises supportsSelection & supportsThumbnails"
            )

            // Запрос миниатюры PNG + .txt без сжигания одноразовой ссылки (claimFlag == false)
            let thumbReqImg = try P2PCrypto.encodeJsonInner(P2PWire.innerRequestThumbnail, payload: P2PRequestThumbnailPayload(fileId: imgEntry!.id, maxSide: 200))
            try await sender1.handleIncomingMessage(try rCipher1.encrypt(thumbReqImg))
            let thumbRespImg = try P2PCrypto.decodeThumbnailDataInner(try await readPlain1(&sIter1, rCipher1))
            check(
                thumbRespImg.ok && thumbRespImg.mimeType == "image/jpeg" && thumbRespImg.data.count > 0 && thumbRespImg.data.count <= P2PShareConstants.maxThumbnailBytes,
                "Stage 3: macOS ImageIO thumbnail generated as JPEG <= 48 KiB"
            )

            let thumbReqTxt = try P2PCrypto.encodeJsonInner(P2PWire.innerRequestThumbnail, payload: P2PRequestThumbnailPayload(fileId: txtEntry!.id, maxSide: 200))
            try await sender1.handleIncomingMessage(try rCipher1.encrypt(thumbReqTxt))
            let thumbRespTxt = try P2PCrypto.decodeThumbnailDataInner(try await readPlain1(&sIter1, rCipher1))
            check(!thumbRespTxt.ok && !claimFlag.get(), "Stage 3: thumbnail requests return ok=false for non-images and never claim link")

            // Согласуем выбор 3 файлов
            try await sender1.handleIncomingMessage(try rCipher1.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerSelectFiles, payload: P2PSelectFilesPayload(fileIds: selectedIds))))
            let selAck1 = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter1, rCipher1), expectedType: P2PWire.innerSelectAck, as: P2PSelectAckPayload.self)
            check(
                selAck1.ok && selAck1.selectedCount == 3 && selAck1.totalSize == selectedTotal && selectionHookCount.get() == 3,
                "Stage 3: SELECT_FILES locks 3-file subset and reports recalculated size"
            )

            // Запрос невыбранного файла должен отклоняться RANGE_ACK(ok: false)
            let unselectedId = prepared.manifest.files.first { !selectedIds.contains($0.id) }!.id
            try await sender1.handleIncomingMessage(try rCipher1.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: P2PRequestRangePayload(fileId: unselectedId, offset: 0, tailHash: nil, creditBytes: 1_048_576))))
            let rejRangeAck = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter1, rCipher1), expectedType: P2PWire.innerRangeAck, as: P2PRangeAckPayload.self)
            check(!rejRangeAck.ok && !claimFlag.get(), "Stage 3: unselected file REQUEST_RANGE is rejected with ok=false without claiming link")

            // Скачиваем 1-й выбранный файл (заметка.txt)
            try await sender1.handleIncomingMessage(try rCipher1.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: P2PRequestRangePayload(fileId: selectedIds[0], offset: 0, tailHash: nil, creditBytes: 1_048_576))))
            _ = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter1, rCipher1), expectedType: P2PWire.innerRangeAck, as: P2PRangeAckPayload.self)
            check(claimFlag.get(), "Stage 3: valid selected file REQUEST_RANGE claims link")
            _ = try P2PCrypto.decodeChunkInner(try await readPlain1(&sIter1, rCipher1))
            let comp0 = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter1, rCipher1), expectedType: P2PWire.innerFileComplete, as: P2PFileCompletePayload.self)
            let savedHashes = await sender1.currentVerifiedHashes()
            let savedSelection = await sender1.currentSelectedFileIds()
            pair1.sender.close()
            pair1.receiver.close()

            // Возобновление MODE_RESUME с сохранённым выбором
            let pair2 = InMemoryP2PTransport.makePair()
            let completeFlag2 = AtomicBool()
            let sender2 = P2PSenderProtocolSession(
                preparedShare: prepared,
                sessionIdBytes: sid,
                secretBytes: secret,
                resumeTokenBytes: resumeTok,
                mode: P2PWire.modeResume,
                transport: pair2.sender,
                hooks: P2PSenderHooks(
                    onClaimRequired: { _ in },
                    onAuthRejected: {},
                    onTransferStarted: {},
                    onProgress: { _, _ in },
                    onTransferComplete: { _ in completeFlag2.set(true) }
                ),
                previouslyVerifiedHashes: savedHashes,
                previouslySelectedFileIds: savedSelection
            )
            try pair2.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
            let o2 = pair2.sender.localSDP!
            try pair2.receiver.setRemoteDescription(sdp: o2, type: "offer")
            let a2 = pair2.receiver.localSDP!
            try pair2.sender.setRemoteDescription(sdp: a2, type: "answer")
            try await sender2.setFingerprints(localSDP: o2, remoteSDP: a2)
            try await sender2.handleTransportOpen()

            var sIter2 = pair2.receiver.events.makeAsyncIterator()
            var sHello2Data: Data?
            while let ev = await sIter2.next() {
                if case .dataChannelMessage(let d) = ev { sHello2Data = d; break }
            }
            let sHello2 = try P2PCrypto.decodeHello(sHello2Data!, expectedType: P2PWire.msgHelloSender)
            let rKP2 = P2PCrypto.generateEphemeralKeyPair()
            let rNonce2 = P2PCrypto.randomBytes(count: 32)
            try await sender2.handleIncomingMessage(
                try P2PCrypto.encodeHello(type: P2PWire.msgHelloReceiver, mode: P2PWire.modeResume, publicKeyBytes: rKP2.publicKeyBytes, nonce: rNonce2)
            )
            let th2 = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sid,
                mode: P2PWire.modeResume,
                fpSender: try P2PCrypto.extractDtlsFingerprint(sdp: o2),
                fpReceiver: try P2PCrypto.extractDtlsFingerprint(sdp: a2),
                pubSender: sHello2.publicKeyBytes,
                pubReceiver: rKP2.publicKeyBytes,
                nonceSender: sHello2.nonce,
                nonceReceiver: rNonce2
            )
            let rKeys2 = try P2PCrypto.deriveHandshakeKeys(
                mode: P2PWire.modeResume,
                sessionIdBytes: sid,
                secretBytes: secret,
                resumeTokenBytes: resumeTok,
                localPrivateKey: rKP2.privateKey,
                remotePublicKeyBytes: sHello2.publicKeyBytes,
                transcriptHash: th2
            )
            let rCipher2 = try P2PSessionCipher(sessionKey: rKeys2.sessionKey, sessionIdBytes: sid, localRole: .receiver, epoch: 0)
            try await sender2.handleIncomingMessage(P2PCrypto.computeAuthMessage(authKey: rKeys2.authKey, transcriptHash: th2, role: .receiver))

            _ = try await readPlain1(&sIter2, rCipher2) // MANIFEST

            // Попытка сменить набор при resume должна быть отклонена
            try await sender2.handleIncomingMessage(try rCipher2.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerSelectFiles, payload: P2PSelectFilesPayload(fileIds: [selectedIds[0]]))))
            let badSelAck = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerSelectAck, as: P2PSelectAckPayload.self)
            check(!badSelAck.ok, "Stage 3: changing selected subset on resume is rejected")

            // Повторное подтверждение прежнего набора проходит
            try await sender2.handleIncomingMessage(try rCipher2.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerSelectFiles, payload: P2PSelectFilesPayload(fileIds: selectedIds))))
            let okSelAck2 = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerSelectAck, as: P2PSelectAckPayload.self)
            check(okSelAck2.ok, "Stage 3: confirming locked subset on resume succeeds")

            // Скачиваем оставшиеся 2 выбранных файла (dupA со смещения 65536 и dupB целиком)
            let dupATail = try P2PFileManifestBuilder.computeTailHash(for: prepared.filesById[selectedIds[1]]!, offset: 65_536)
            try await sender2.handleIncomingMessage(try rCipher2.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: P2PRequestRangePayload(fileId: selectedIds[1], offset: 65_536, tailHash: dupATail, creditBytes: 1_048_576))))
            let dupAAck = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerRangeAck, as: P2PRangeAckPayload.self)
            check(dupAAck.acceptedOffset == 65_536, "Stage 3: resumed selected file continues from verified tailHash offset")
            _ = try P2PCrypto.decodeChunkInner(try await readPlain1(&sIter2, rCipher2))
            let comp1 = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerFileComplete, as: P2PFileCompletePayload.self)

            try await sender2.handleIncomingMessage(try rCipher2.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: P2PRequestRangePayload(fileId: selectedIds[2], offset: 0, tailHash: nil, creditBytes: 1_048_576))))
            _ = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerRangeAck, as: P2PRangeAckPayload.self)
            _ = try P2PCrypto.decodeChunkInner(try await readPlain1(&sIter2, rCipher2))
            let comp2 = try P2PCrypto.decodeJsonInner(try await readPlain1(&sIter2, rCipher2), expectedType: P2PWire.innerFileComplete, as: P2PFileCompletePayload.self)

            let verifiedSubset = [
                P2PVerifiedFile(fileId: selectedIds[0], size: prepared.filesById[selectedIds[0]]!.size, sha256: comp0.sha256),
                P2PVerifiedFile(fileId: selectedIds[1], size: prepared.filesById[selectedIds[1]]!.size, sha256: comp1.sha256),
                P2PVerifiedFile(fileId: selectedIds[2], size: prepared.filesById[selectedIds[2]]!.size, sha256: comp2.sha256),
            ]
            try await sender2.handleIncomingMessage(try rCipher2.encrypt(try P2PCrypto.encodeJsonInner(P2PWire.innerTransferCompleteAck, payload: P2PTransferCompleteAckPayload(mode: "opfs_verified", verifiedFiles: verifiedSubset))))
            check(completeFlag2.get(), "Stage 3: TRANSFER_COMPLETE_ACK succeeds for verified 3-file subset after resume")
            pair2.sender.close()
            pair2.receiver.close()

            // Обратная совместимость: старый получатель (P2PReceiverProtocolSession без SELECT_FILES) качает весь набор
            let compatSrcDir = testRoot.appendingPathComponent("stage3-compat-src", isDirectory: true)
            let compatOutDir = testRoot.appendingPathComponent("stage3-compat-out", isDirectory: true)
            let compatStaging = testRoot.appendingPathComponent("stage3-compat-staging", isDirectory: true)
            try FileManager.default.createDirectory(at: compatSrcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: compatOutDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: compatStaging, withIntermediateDirectories: true)
            let compatFile = compatSrcDir.appendingPathComponent("compat.txt")
            try Data("Old receiver compatibility check".utf8).write(to: compatFile)
            let compatOutcome = try await runInMemoryTransfer(sourceURLs: [compatFile], destinationDir: compatOutDir, stagingRoot: compatStaging)
            check(compatOutcome.completeCalled, "Stage 3: backward compatibility with legacy receiver (no SELECT_FILES)")
        } catch {
            check(false, "Stage 3 showcase suite failed: \(error.localizedDescription)")
        }

        // MARK: - 11. Direct P2P Connectivity settings, RouterPortMapper & STUN probe

        print("— 11. P2PConnectivitySettings, RouterPortMapper и STUN-зонд")
        do {
            // Defaults
            let defaultsSuiteName = "downdone-verify-11c-p2p-\(UUID().uuidString)"
            guard let isoDefaults = UserDefaults(suiteName: defaultsSuiteName) else {
                throw P2PShareError.protocolError("Failed to create isolated UserDefaults suite")
            }
            defer { isoDefaults.removePersistentDomain(forName: defaultsSuiteName) }

            var conn = P2PConnectivitySettings.load(defaults: isoDefaults)
            check(
                !conn.enableIceTcp
                    && !conn.enableExtraStunServers
                    && !conn.enablePortMapping
                    && !conn.enableIceUdpMux
                    && !conn.enableIpv6
                    && conn.enabledCount == 0
                    && !conn.allEnabled,
                "P2PConnectivitySettings: по умолчанию все 5 методов выключены"
            )

            // setAll & UserDefaults round-trip
            conn.setAll(true)
            check(
                conn.enabledCount == P2PConnectivitySettings.totalMethodCount && conn.allEnabled,
                "P2PConnectivitySettings: setAll(true) включает все 5 методов"
            )
            conn.save(defaults: isoDefaults)
            let reloaded = P2PConnectivitySettings.load(defaults: isoDefaults)
            check(reloaded == conn && reloaded.allEnabled, "P2PConnectivitySettings: round-trip через UserDefaults (allEnabled)")

            conn.enableIceUdpMux = false
            conn.save(defaults: isoDefaults)
            let partial = P2PConnectivitySettings.load(defaults: isoDefaults)
            check(partial.enabledCount == 4 && !partial.allEnabled, "P2PConnectivitySettings: частичное отключение обновляет enabledCount")

            conn.setAll(false)
            conn.save(defaults: isoDefaults)
            let cleared = P2PConnectivitySettings.load(defaults: isoDefaults)
            check(cleared.enabledCount == 0 && !cleared.allEnabled, "P2PConnectivitySettings: setAll(false) выключает все методы")

            // effectiveIceServers (strictly STUN-only)
            let rawServers = [
                "stun:dd.denbych.com:3478",
                "turn:relay.example.com:3478",
                "turns:relay.example.com:5349"
            ]
            let baseEffective = cleared.effectiveIceServers(from: rawServers)
            check(
                baseEffective == ["stun:dd.denbych.com:3478"],
                "P2PConnectivitySettings: effectiveIceServers без резервных возвращает только STUN (отбрасывает turn/turns)"
            )

            var withExtra = cleared
            withExtra.enableExtraStunServers = true
            let extraEffective = withExtra.effectiveIceServers(from: rawServers)
            check(
                extraEffective.contains("stun:dd.denbych.com:3478")
                    && P2PConnectivitySettings.backupStunServers.allSatisfy { extraEffective.contains($0) }
                    && extraEffective.allSatisfy { $0.lowercased().hasPrefix("stun:") },
                "P2PConnectivitySettings: effectiveIceServers добавляет резервные STUN и не пропускает TURN"
            )

            // RouterPortMapper: RFC1918 LAN IPv4 validation
            for okIP in ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1"] {
                check(RouterPortMapper.isPrivateLANIPv4(okIP), "RouterPortMapper: принимает RFC1918 \(okIP)")
            }
            for badIP in ["127.0.0.1", "169.254.169.254", "100.64.0.1", "8.8.8.8", "172.15.0.1", "172.32.0.1", "010.0.0.1", "192.168.1.256"] {
                check(!RouterPortMapper.isPrivateLANIPv4(badIP), "RouterPortMapper: отклоняет не-LAN \(badIP)")
            }

            // NAT-PMP packet build & response parse
            let natReq = RouterPortMapper.buildNatPmpMappingPacket(
                protocolKind: .udp,
                internalPort: 51234,
                externalPort: 51234,
                lifetimeSeconds: 3600
            )
            check(
                natReq.count == 12 && natReq[0] == 0 && natReq[1] == 1 && natReq[4] == 0xC8 && natReq[5] == 0x22,
                "RouterPortMapper: NAT-PMP UDP пакет сформирован корректно"
            )
            var natResp = Data([
                0x00, 129,       // version 0, opcode 128 + 1 (UDP)
                0x00, 0x00,      // result code = 0
                0x00, 0x00, 0x00, 0x10, // epoch
                0xC8, 0x22,      // internal port 51234
                0xC8, 0x23,      // external port 51235
                0x00, 0x00, 0x0E, 0x10  // lifetime 3600
            ])
            if let parsed = RouterPortMapper.parseNatPmpMappingResponse(natResp) {
                check(
                    parsed.resultCode == 0 && parsed.internalPort == 51234 && parsed.externalPort == 51235 && parsed.lifetime == 3600,
                    "RouterPortMapper: NAT-PMP ответ распарсен корректно"
                )
            } else {
                check(false, "RouterPortMapper: NAT-PMP ответ не распарсен")
            }
            natResp[1] = 130 // TCP response opcode
            check(RouterPortMapper.parseNatPmpMappingResponse(natResp) != nil, "RouterPortMapper: NAT-PMP TCP ответ принимается")
            natResp[0] = 1 // wrong version
            check(RouterPortMapper.parseNatPmpMappingResponse(natResp) == nil, "RouterPortMapper: NAT-PMP неверная версия отклоняется")

            // UPnP IGD control URL extraction & SSRF guard
            let baseURL = URL(string: "http://192.168.1.1:5000/rootDesc.xml")!
            let validXML = """
            <root><device><serviceList><service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>/ctl/IPConn</controlURL>
            </service></serviceList></device></root>
            """
            if let info = RouterPortMapper.extractUPnPControlInfo(xml: validXML, baseURL: baseURL) {
                check(
                    info.controlURL.absoluteString == "http://192.168.1.1:5000/ctl/IPConn"
                        && info.serviceType == "urn:schemas-upnp-org:service:WANIPConnection:1",
                    "RouterPortMapper: UPnP relative LAN controlURL извлечён корректно"
                )
            } else {
                check(false, "RouterPortMapper: валидный UPnP XML не распарсен")
            }
            let ssrfLoopbackXML = """
            <service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>http://127.0.0.1/ctl/IPConn</controlURL>
            </service>
            """
            check(
                RouterPortMapper.extractUPnPControlInfo(xml: ssrfLoopbackXML, baseURL: baseURL) == nil,
                "RouterPortMapper: UPnP SSRF на 127.0.0.1 отклонён"
            )
            let ssrfPublicXML = """
            <service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>http://8.8.8.8/ctl/IPConn</controlURL>
            </service>
            """
            check(
                RouterPortMapper.extractUPnPControlInfo(xml: ssrfPublicXML, baseURL: baseURL) == nil,
                "RouterPortMapper: UPnP SSRF на публичный IP отклонён"
            )

            // STUN Binding Request & XOR-MAPPED-ADDRESS IPv4 round-trip
            let txID = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
            let stunReq = P2PConnectivityProbe.buildStunBindingRequest(transactionID: txID)
            check(
                stunReq.count == 20
                    && stunReq[0] == 0x00 && stunReq[1] == 0x01
                    && stunReq[4] == 0x21 && stunReq[5] == 0x12 && stunReq[6] == 0xA4 && stunReq[7] == 0x42
                    && Data(stunReq[8..<20]) == txID,
                "P2PConnectivityProbe: STUN Binding Request сформирован по RFC 5389"
            )
            // IP 203.0.113.42, port 45678 (0xB26E) XOR magic cookie (0x2112A442)
            let targetPort: UInt16 = 45678
            let xPort = targetPort ^ 0x2112
            var stunResp = Data([
                0x01, 0x01,       // Binding Success Response
                0x00, 0x0C,       // Message length = 12 bytes (1 attribute)
                0x21, 0x12, 0xA4, 0x42 // Magic Cookie
            ])
            stunResp.append(txID)
            let xPortHi = UInt8((xPort >> 8) & 0xFF)
            let xPortLo = UInt8(xPort & 0xFF)
            let attrBytes: [UInt8] = [
                0x00, 0x20,       // XOR-MAPPED-ADDRESS
                0x00, 0x08,       // Attribute length = 8
                0x00, 0x01,       // Reserved, Family IPv4
                xPortHi, xPortLo,
                203 ^ 0x21, 0 ^ 0x12, 113 ^ 0xA4, 42 ^ 0x42
            ]
            stunResp.append(contentsOf: attrBytes)
            check(
                P2PConnectivityProbe.parseStunXorMappedAddress(response: stunResp, expectedTransactionID: txID) == "203.0.113.42:45678",
                "P2PConnectivityProbe: STUN XOR-MAPPED-ADDRESS IPv4 декодирован корректно"
            )
            let wrongTx = Data([12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
            check(
                P2PConnectivityProbe.parseStunXorMappedAddress(response: stunResp, expectedTransactionID: wrongTx) == nil,
                "P2PConnectivityProbe: STUN ответ с чужим transactionID отклонён"
            )

            // Contextual connectivity hints metadata & helpers
            var torrentConn = P2PConnectivitySettings()
            check(!torrentConn.torrentMethodsEnabled, "P2PConnectivitySettings: torrentMethodsEnabled=false по умолчанию")
            torrentConn.enablePortMapping = true
            check(!torrentConn.torrentMethodsEnabled, "P2PConnectivitySettings: torrentMethodsEnabled=false при одном включённом методе")
            torrentConn.enableIpv6 = true
            check(torrentConn.torrentMethodsEnabled, "P2PConnectivitySettings: torrentMethodsEnabled=true при UPnP/NAT-PMP + IPv6")

            let defaultShareItem = P2PShareSessionItem(
                id: UUID(),
                sessionId: "test-session",
                shareName: "file.bin",
                fileCount: 1,
                totalSize: 100,
                bytesSent: 0,
                speedBytesPerSec: nil,
                shareableURL: URL(string: "https://dd.denbych.com/s/test#sec")!,
                redactedURL: URL(string: "https://dd.denbych.com/s/test")!,
                state: .waitingForReceiver,
                createdAt: Date(),
                idleExpiresAt: nil,
                resumeExpiresAt: nil,
                errorMessage: nil
            )
            check(!defaultShareItem.isConnectivityError, "P2PShareSessionItem: isConnectivityError=false по умолчанию")

            var p2pJob = DownloadJob(
                accountID: "p2p",
                remoteName: "DownDone P2P",
                providerID: .p2pShare,
                engineID: .p2pShare,
                sourcePath: "https://dd.denbych.com/s/abc",
                name: "shared.zip",
                isDirectory: false,
                destinationURL: testRoot.appendingPathComponent("shared.zip"),
                expectedSize: 100,
                allowOverwrite: false
            )
            check(!p2pJob.p2pNeedsConnectivityHelp, "DownloadJob: p2pNeedsConnectivityHelp=false без сетевой ошибки")
            p2pJob.metadata["p2pConnectivityFailure"] = "true"
            check(p2pJob.p2pNeedsConnectivityHelp, "DownloadJob: p2pNeedsConnectivityHelp=true при флаге p2pConnectivityFailure")
            p2pJob.metadata.removeValue(forKey: "p2pConnectivityFailure")
            p2pJob.errorMessage = P2PShareConstants.natFailureMessage
            check(p2pJob.p2pNeedsConnectivityHelp, "DownloadJob: p2pNeedsConnectivityHelp=true при natFailureMessage")

            var nonP2pJob = DownloadJob(
                accountID: "http",
                remoteName: "HTTP",
                providerID: .http,
                engineID: .aria2,
                sourcePath: "https://example.com/archive.zip",
                name: "archive.zip",
                isDirectory: false,
                destinationURL: testRoot.appendingPathComponent("archive.zip"),
                expectedSize: 100,
                allowOverwrite: false
            )
            nonP2pJob.metadata["p2pConnectivityFailure"] = "true"
            check(!nonP2pJob.p2pNeedsConnectivityHelp, "DownloadJob: p2pNeedsConnectivityHelp=false для non-P2P движка")

            // Resume store lookup by sessionId & adopt to new jobID
            let adoptDir = testRoot.appendingPathComponent("p2p-adopt", isDirectory: true)
            let adoptStore = P2PResumeStore(baseDirectory: adoptDir)
            let oldJobID = UUID()
            let newJobID = UUID()
            let adoptSid = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let adoptSecret = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let adoptTokenHex = P2PCrypto.bytesToHex(P2PCrypto.randomBytes(count: 32))
            let oldStaging = adoptStore.stagingDirectory(for: oldJobID)
            try FileManager.default.createDirectory(at: oldStaging, withIntermediateDirectories: true)
            let partialData = Data("partial-bytes-123".utf8)
            try partialData.write(to: oldStaging.appendingPathComponent("movie.mp4"))

            let adoptManifest = P2PManifest(
                shareName: "movie.mp4",
                totalSize: 1000,
                isMultiFile: false,
                files: [P2PFileEntry(id: 0, relPath: "movie.mp4", size: 1000)]
            )
            let oldState = P2PReceiverResumeState(
                jobID: oldJobID,
                sessionId: adoptSid,
                baseURLString: "https://dd.denbych.com",
                secretString: adoptSecret,
                resumeTokenHex: adoptTokenHex,
                manifest: adoptManifest,
                currentFileIndex: 0,
                currentFileOffset: UInt64(partialData.count),
                completedFiles: [],
                stagingRootPath: oldStaging.path,
                destinationDirectoryPath: testRoot.path,
                allowOverwrite: false,
                expiresAt: Date().addingTimeInterval(600)
            )
            try adoptStore.save(oldState)

            let foundBySession = adoptStore.load(sessionId: adoptSid)
            check(foundBySession?.jobID == oldJobID, "P2PResumeStore.load(sessionId:) находит активное resume-состояние")

            if let foundBySession {
                let adopted = try adoptStore.adopt(state: foundBySession, toJobID: newJobID)
                let newStagingFile = adoptStore.stagingDirectory(for: newJobID).appendingPathComponent("movie.mp4")
                check(adopted.jobID == newJobID, "P2PResumeStore.adopt меняет jobID на новый")
                check(!FileManager.default.fileExists(atPath: adoptStore.stateFileURL(for: oldJobID).path), "P2PResumeStore.adopt удаляет старый state-файл")
                check((try? Data(contentsOf: newStagingFile)) == partialData, "P2PResumeStore.adopt переносит staging-данные без потерь")
                check(adopted.expiresAt > Date().addingTimeInterval(3600), "P2PResumeStore.adopt продлевает expiresAt")
            } else {
                check(false, "P2PResumeStore.adopt пропущен: не найдено состояние по sessionId")
            }

            // DownloadManager.enqueue reuses existing failed P2P job when resumable state exists
            let reuseDir = testRoot.appendingPathComponent("p2p-reuse-resume", isDirectory: true)
            let reuseStore = P2PResumeStore(baseDirectory: reuseDir)
            let reuseEngine = MockResumableP2PEngine(
                resumeStore: reuseStore,
                deliveredURL: testRoot.appendingPathComponent("reuse.bin")
            )
            reuseEngine.forceFailAll = true
            let reuseManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: testRoot.appendingPathComponent("reuse-history.json")),
                p2pEngine: reuseEngine,
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            let reuseSid = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16))
            let reuseSecret = P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32))
            let reuseFullURL = URL(string: "https://dd.denbych.com/s/\(reuseSid)#\(reuseSecret)")!
            let reuseReq = DownloadRequest(
                accountID: "p2p-share",
                remoteName: "DownDone P2P",
                providerID: .p2pShare,
                engineID: .p2pShare,
                resourceType: .file,
                sourcePath: "https://dd.denbych.com/s/\(reuseSid)",
                name: "reuse.bin",
                isDirectory: false,
                expectedSize: nil,
                destinationURL: testRoot.appendingPathComponent("reuse.bin"),
                allowOverwrite: false,
                transientSourceURL: reuseFullURL
            )
            let firstID = reuseManager.enqueue([reuseReq])[0]
            try? await Task.sleep(nanoseconds: 250_000_000)
            let secondID = reuseManager.enqueue([reuseReq])[0]
            check(firstID == secondID, "DownloadManager.enqueue переиспользует failed P2P job с живым resume вместо создания дубликата")
            reuseManager.saveHistoryNow()

            // Signaling STATE_CHANGED parsing
            let scJSON = #"{"type":"STATE_CHANGED","state":"interrupted","resumeExpiresAt":"2026-12-24T03:00:00.000Z"}"#
            if case .stateChanged(let scState, let scExp)? = P2PSignalingClient.parseEvent(from: scJSON) {
                check(scState == "interrupted" && scExp != nil, "P2PSignalingClient.parseEvent разбирает STATE_CHANGED(interrupted) с resumeExpiresAt")
            } else {
                check(false, "P2PSignalingClient.parseEvent не разобрал STATE_CHANGED")
            }

            // Unlimited / custom duration defaults & local 30-day retention constant
            check(
                P2PShareConstants.localResumeRetentionSeconds == 30 * 24 * 60 * 60,
                "P2PShareConstants.localResumeRetentionSeconds == 30 дней"
            )
            check(
                defaultShareItem.durationHours == nil && !defaultShareItem.isUnlimited,
                "P2PShareSessionItem: durationHours=nil и isUnlimited=false по умолчанию"
            )
        } catch {
            check(false, "Тест P2PConnectivitySettings/RouterPortMapper/STUN упал: \(error.localizedDescription)")
        }

        // Post-download power actions (sleep / quit / cancel / new-work-cancels-countdown)
        do {
            let defaultsKey = "DownDone.quitAfterDownloads"
            let savedQuitPref = UserDefaults.standard.object(forKey: defaultsKey)
            defer {
                if let savedQuitPref {
                    UserDefaults.standard.set(savedQuitPref, forKey: defaultsKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: defaultsKey)
                }
            }
            UserDefaults.standard.set(false, forKey: defaultsKey)

            let powerRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("downdone-power-verify-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: powerRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: powerRoot) }

            var sleepCalls = 0
            var quitCalls = 0
            let sampleOffer = LANOffer(
                senderID: "peer-1",
                senderName: "Peer",
                os: "mac",
                shareName: "power.bin",
                fileCount: 1,
                totalBytes: 128,
                preview: [],
                isMultiFile: false
            )

            // Countdown + cancel + new-work-cancels-countdown
            let countdownManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: powerRoot.appendingPathComponent("h1.json")),
                postDownloadCountdownSeconds: 5,
                systemSleepHandler: { sleepCalls += 1; return true },
                appQuitHandler: { quitCalls += 1 },
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            countdownManager.sleepAfterDownloads = true
            countdownManager.quitAfterDownloads = true

            let failID = UUID()
            countdownManager.beginLANReceive(id: failID, offer: sampleOffer, directory: powerRoot, cancel: {})
            countdownManager.finishLANReceive(id: failID, result: .failure(CancellationError()))
            check(countdownManager.pendingPostDownloadAction == nil, "PostDownload: отмена без завершённых загрузок не запускает отсчёт")

            let okID1 = UUID()
            countdownManager.beginLANReceive(id: okID1, offer: sampleOffer, directory: powerRoot, cancel: {})
            countdownManager.finishLANReceive(id: okID1, result: .success(powerRoot.appendingPathComponent("power.bin")))
            check(countdownManager.pendingPostDownloadAction?.action == .sleepAndQuit, "PostDownload: завершение запускает отсчёт sleepAndQuit")
            check(countdownManager.pendingPostDownloadAction?.secondsRemaining == 5, "PostDownload: стартовое время отсчёта == 5")

            let newWorkID = UUID()
            countdownManager.beginLANReceive(id: newWorkID, offer: sampleOffer, directory: powerRoot, cancel: {})
            check(countdownManager.pendingPostDownloadAction == nil, "PostDownload: новая загрузка отменяет активный отсчёт")
            check(countdownManager.sleepAfterDownloads && countdownManager.quitAfterDownloads, "PostDownload: новая загрузка сохраняет включённые опции")
            countdownManager.finishLANReceive(id: newWorkID, result: .success(powerRoot.appendingPathComponent("power.bin")))
            check(countdownManager.pendingPostDownloadAction?.action == .sleepAndQuit, "PostDownload: после новой загрузки отсчёт снова запускается")

            countdownManager.cancelPendingPostDownloadAction(disarmSleep: true)
            check(countdownManager.pendingPostDownloadAction == nil, "PostDownload: Cancel снимает отсчёт")
            check(!countdownManager.sleepAfterDownloads, "PostDownload: Cancel сбрасывает разовую опцию сна")
            check(countdownManager.quitAfterDownloads, "PostDownload: Cancel не сбрасывает постоянную настройку выхода")
            check(sleepCalls == 0 && quitCalls == 0, "PostDownload: при отмене sleep/quit не вызываются")

            // Immediate execution when countdown == 0
            let instantManager = DownloadManager(
                maxConcurrentDownloads: 1,
                historyStore: DownloadHistoryStore(fileURL: powerRoot.appendingPathComponent("h2.json")),
                postDownloadCountdownSeconds: 0,
                systemSleepHandler: { sleepCalls += 1; return true },
                appQuitHandler: { quitCalls += 1 },
                serviceProvider: { _ in throw DownloadEngineError.unsupportedEngine }
            )
            instantManager.sleepAfterDownloads = true
            instantManager.quitAfterDownloads = true
            let instantID = UUID()
            instantManager.beginLANReceive(id: instantID, offer: sampleOffer, directory: powerRoot, cancel: {})
            instantManager.finishLANReceive(id: instantID, result: .success(powerRoot.appendingPathComponent("power.bin")))
            check(sleepCalls == 1 && quitCalls == 1, "PostDownload: sleepAndQuit вызывает sleep и quit по разу")
            check(!instantManager.sleepAfterDownloads, "PostDownload: sleepAfterDownloads сбрасывается после срабатывания")
            instantManager.cancelAllImmediately()
            countdownManager.cancelAllImmediately()
        } catch {
            check(false, "Тест PostDownload power actions упал: \(error.localizedDescription)")
        }

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 11C ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    // MARK: - In-memory transfer harnesses

    private struct TransferOutcome {
        let claimCalled: Bool
        let completeCalled: Bool
        let minChunkOffsetSent: UInt64
    }

    private static func runInMemoryTransfer(
        sourceURLs: [URL],
        destinationDir: URL,
        stagingRoot: URL
    ) async throws -> TransferOutcome {
        let prepared = try P2PFileManifestBuilder.build(from: sourceURLs)
        let sid = P2PCrypto.randomBytes(count: 16)
        let secret = P2PCrypto.randomBytes(count: 32)
        let resumeTok = P2PCrypto.randomBytes(count: 32)
        let pair = InMemoryP2PTransport.makePair()

        let claimFlag = AtomicBool()
        let completeFlag = AtomicBool()

        let sender = P2PSenderProtocolSession(
            preparedShare: prepared,
            sessionIdBytes: sid,
            secretBytes: secret,
            resumeTokenBytes: resumeTok,
            mode: P2PWire.modeInitial,
            transport: pair.sender,
            hooks: P2PSenderHooks(
                onClaimRequired: { _ in claimFlag.set(true) },
                onAuthRejected: {},
                onTransferStarted: {},
                onProgress: { _, _ in },
                onTransferComplete: { _ in completeFlag.set(true) }
            )
        )
        let receiver = P2PReceiverProtocolSession(
            sessionIdBytes: sid,
            secretBytes: secret,
            mode: P2PWire.modeInitial,
            stagingRootURL: stagingRoot,
            transport: pair.receiver,
            hooks: P2PReceiverHooks(
                onManifestReceived: { _, _ in },
                onStateCheckpoint: { _, _, _ in },
                onProgress: { _, _, _ in },
                onBeforeCompleteAck: { manifest, _ in
                    _ = try P2PDownloadEngine.finalizeDeliveredFiles(
                        manifest: manifest,
                        stagingRootURL: stagingRoot,
                        destinationDirectory: destinationDir,
                        allowOverwrite: false
                    )
                }
            )
        )

        try await pumpPair(pair: pair, sender: sender, receiver: receiver)
        return TransferOutcome(claimCalled: claimFlag.get(), completeCalled: completeFlag.get(), minChunkOffsetSent: 0)
    }

    private static func runInMemoryResumeTransfer(
        sourceURL: URL,
        stagingRoot: URL,
        destinationDir: URL,
        startOffset: UInt64
    ) async throws -> TransferOutcome {
        let prepared = try P2PFileManifestBuilder.build(from: [sourceURL])
        let sid = P2PCrypto.randomBytes(count: 16)
        let secret = P2PCrypto.randomBytes(count: 32)
        let resumeTok = P2PCrypto.randomBytes(count: 32)
        let pair = InMemoryP2PTransport.makePair()

        let completeFlag = AtomicBool()
        let minOffsetBox = MinOffsetBox()

        let sender = P2PSenderProtocolSession(
            preparedShare: prepared,
            sessionIdBytes: sid,
            secretBytes: secret,
            resumeTokenBytes: resumeTok,
            mode: P2PWire.modeResume,
            transport: pair.sender,
            hooks: P2PSenderHooks(
                onClaimRequired: { _ in },
                onAuthRejected: {},
                onTransferStarted: {},
                onProgress: { sent, _ in minOffsetBox.record(sent) },
                onTransferComplete: { _ in completeFlag.set(true) }
            )
        )
        let receiver = P2PReceiverProtocolSession(
            sessionIdBytes: sid,
            secretBytes: secret,
            mode: P2PWire.modeResume,
            stagingRootURL: stagingRoot,
            transport: pair.receiver,
            hooks: P2PReceiverHooks(
                onManifestReceived: { _, _ in },
                onStateCheckpoint: { _, _, _ in },
                onProgress: { _, _, _ in },
                onBeforeCompleteAck: { manifest, _ in
                    _ = try P2PDownloadEngine.finalizeDeliveredFiles(
                        manifest: manifest,
                        stagingRootURL: stagingRoot,
                        destinationDirectory: destinationDir,
                        allowOverwrite: false
                    )
                }
            ),
            resumeTokenBytes: resumeTok,
            existingManifest: prepared.manifest,
            startFileIndex: 0,
            startFileOffset: startOffset,
            completedFiles: []
        )

        try await pumpPair(pair: pair, sender: sender, receiver: receiver)
        return TransferOutcome(
            claimCalled: false,
            completeCalled: completeFlag.get(),
            minChunkOffsetSent: minOffsetBox.get()
        )
    }

    private static func pumpPair(
        pair: (sender: InMemoryP2PTransport, receiver: InMemoryP2PTransport),
        sender: P2PSenderProtocolSession,
        receiver: P2PReceiverProtocolSession
    ) async throws {
        let senderTask = Task {
            for await ev in pair.sender.events {
                switch ev {
                case .localDescription(let sdp, let type):
                    try await sender.setFingerprints(localSDP: sdp, remoteSDP: nil)
                    if type == "offer" {
                        try await receiver.setFingerprints(localSDP: nil, remoteSDP: sdp)
                        try pair.receiver.setRemoteDescription(sdp: sdp, type: "offer")
                    }
                case .dataChannelOpen:
                    try await sender.handleTransportOpen()
                case .dataChannelMessage(let d):
                    try await sender.handleIncomingMessage(d)
                    if await sender.isCompleted() { return }
                case .bufferedAmountLow:
                    await sender.handleBufferedAmountLow()
                case .dataChannelClosed:
                    return
                default:
                    break
                }
            }
        }
        let receiverTask = Task {
            for await ev in pair.receiver.events {
                switch ev {
                case .localDescription(let sdp, let type):
                    try await receiver.setFingerprints(localSDP: sdp, remoteSDP: nil)
                    if type == "answer" {
                        try await sender.setFingerprints(localSDP: nil, remoteSDP: sdp)
                        try pair.sender.setRemoteDescription(sdp: sdp, type: "answer")
                    }
                case .dataChannelOpen:
                    try await receiver.handleTransportOpen()
                case .dataChannelMessage(let d):
                    try await receiver.handleIncomingMessage(d)
                    if await receiver.isCompleted() { return }
                case .dataChannelClosed:
                    return
                default:
                    break
                }
            }
        }

        try pair.sender.startOffer(channelLabel: P2PWire.dataChannelLabel)
        try await receiverTask.value
        try await senderTask.value
        pair.sender.close()
        pair.receiver.close()
    }
}

private final class AtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var val = false
    func set(_ v: Bool) { lock.lock(); val = v; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return val }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var val = 0
    func set(_ v: Int) { lock.lock(); val = v; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return val }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class CheckpointRecorder: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        let fileIndex: Int
        let offset: UInt64
        let completedCount: Int
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    func record(fileIndex: Int, offset: UInt64, completedCount: Int) {
        lock.lock()
        entries.append(Entry(fileIndex: fileIndex, offset: offset, completedCount: completedCount))
        lock.unlock()
    }
    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class MinOffsetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var firstValue: UInt64?
    func record(_ v: UInt64) {
        lock.lock()
        if firstValue == nil { firstValue = v }
        lock.unlock()
    }
    func get() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return firstValue ?? UInt64.max
    }
}

@MainActor
private final class NoOpP2PEngine: P2PResumableEngine {
    let kind: DownloadEngineKind = .p2pShare
    func hasResumableState(jobID: UUID) -> Bool { false }
    func storeSecret(from url: URL, for jobID: UUID) {}
    func cleanupState(jobID: UUID) {}
    func pause(jobID: UUID) async {}
    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        progress(DownloadEngineProgress(bytes: 100, totalBytes: 100))
    }
}

@MainActor
private func waitUntil11C(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }
    return condition()
}

@MainActor
private final class MockResumableP2PEngine: P2PResumableEngine {
    let kind: DownloadEngineKind = .p2pShare
    let resumeStore: P2PResumeStore
    let deliveredURL: URL

    var forceFailAll = false
    var holdForPauseCancelRace = false
    var holdForTermination = false
    private(set) var resumedWithSameID = false
    private(set) var didEnterPause = false
    private(set) var didPrepareForTermination = false
    private var isTerminating = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?

    init(resumeStore: P2PResumeStore, deliveredURL: URL) {
        self.resumeStore = resumeStore
        self.deliveredURL = deliveredURL
    }

    func resetForRelaunch() {
        isTerminating = false
        resumedWithSameID = false
    }

    func hasResumableState(jobID: UUID) -> Bool {
        resumeStore.load(jobID: jobID) != nil
    }

    func storeSecret(from url: URL, for jobID: UUID) {}

    func cleanupState(jobID: UUID) {
        resumeStore.delete(jobID: jobID)
    }

    func prepareForTermination() async {
        isTerminating = true
        didPrepareForTermination = true
    }

    func cancelQueued(job: DownloadJob) async {
        guard !isTerminating else { return }
        cleanupState(jobID: job.id)
    }

    func pause(jobID: UUID) async {
        didEnterPause = true
    }

    func releasePause() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let staging = resumeStore.stagingDirectory(for: job.id)
        try? SecureFiles.ensurePrivateDirectory(staging)

        func saveSampleResume(offset: UInt64) {
            let m = P2PManifest(
                shareName: deliveredURL.lastPathComponent,
                totalSize: 1000,
                isMultiFile: false,
                files: [P2PFileEntry(id: 0, relPath: deliveredURL.lastPathComponent, size: 1000)]
            )
            let st = P2PReceiverResumeState(
                jobID: job.id,
                sessionId: P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 16)),
                baseURLString: "https://dd.denbych.com",
                secretString: P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 32)),
                resumeTokenHex: P2PCrypto.bytesToHex(P2PCrypto.randomBytes(count: 32)),
                manifest: m,
                currentFileIndex: 0,
                currentFileOffset: offset,
                completedFiles: [],
                stagingRootPath: staging.path,
                destinationDirectoryPath: job.destinationDirectory.path,
                allowOverwrite: job.allowOverwrite,
                expiresAt: Date().addingTimeInterval(3600)
            )
            try? resumeStore.save(st)
        }

        if holdForTermination {
            saveSampleResume(offset: 600)
            let partURL = staging.appendingPathComponent(job.name)
            try? Data(repeating: 0x2A, count: 600).write(to: partURL)
            progress(DownloadEngineProgress(bytes: 600, totalBytes: 1000, stage: .downloading))
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch is CancellationError {
                if !isTerminating {
                    resumeStore.delete(jobID: job.id)
                }
                throw CancellationError()
            }
        }

        if holdForPauseCancelRace {
            saveSampleResume(offset: 400)
            progress(DownloadEngineProgress(bytes: 400, totalBytes: 1000, stage: .downloading))
            await withCheckedContinuation { cont in
                self.pauseContinuation = cont
            }
            throw DownloadEngineError.pausedByUser
        }

        if forceFailAll {
            saveSampleResume(offset: 250)
            progress(DownloadEngineProgress(bytes: 250, totalBytes: 1000, stage: .downloading))
            throw P2PShareError.natFailure
        }

        if let saved = resumeStore.load(jobID: job.id) {
            resumedWithSameID = (saved.jobID == job.id)
            progress(DownloadEngineProgress(
                bytes: 1000,
                totalBytes: 1000,
                stage: .finishing,
                deliveredName: deliveredURL.lastPathComponent,
                deliveredDestinationURL: deliveredURL,
                deliveredIsDirectory: false
            ))
            resumeStore.delete(jobID: job.id)
            return
        }

        saveSampleResume(offset: 500)
        progress(DownloadEngineProgress(bytes: 500, totalBytes: 1000, stage: .downloading))
        throw P2PShareError.protocolError("Имитация разрыва сети посередине")
    }
}
