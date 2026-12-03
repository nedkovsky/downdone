import CryptoKit
import Foundation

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
    private(set) var resumedWithSameID = false
    private(set) var didEnterPause = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?

    init(resumeStore: P2PResumeStore, deliveredURL: URL) {
        self.resumeStore = resumeStore
        self.deliveredURL = deliveredURL
    }

    func hasResumableState(jobID: UUID) -> Bool {
        resumeStore.load(jobID: jobID) != nil
    }

    func storeSecret(from url: URL, for jobID: UUID) {}

    func cleanupState(jobID: UUID) {
        resumeStore.delete(jobID: jobID)
    }

    func cancelQueued(job: DownloadJob) async {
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
