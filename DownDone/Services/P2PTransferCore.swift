import CryptoKit
import Darwin
import Foundation

/// События обратного вызова протокола отправителя (для интеграции с Signaling / UI).
struct P2PSenderHooks: Sendable {
    /// Вызывается на `mode == 0x01` при первом запросе передачи (`REQUEST_RANGE` или
    /// `TRANSFER_COMPLETE_ACK` для пустой шары) ПОСЛЕ доставки `MANIFEST` получателю и
    /// ДО отправки `RANGE_ACK` или файловых байтов.
    /// Должен выполнить атомарный `CLAIM(resumeAuthKey, peerId)` на сервере сигналинга.
    let onClaimRequired: @Sendable (_ resumeAuthKeyHex: String) async throws -> Void
    /// Вызывается при ошибке проверки `AUTH_RECEIVER` (для отправки `AUTH_REJECTED` на сигналинг).
    let onAuthRejected: @Sendable () async -> Void
    /// Вызывается после успешного `CLAIM` на `mode == 0x01` (для отправки `TRANSFER_STARTED`).
    let onTransferStarted: @Sendable () async -> Void
    /// Вызывается по мере отправки байтов.
    let onProgress: @Sendable (_ bytesSent: UInt64, _ totalBytes: UInt64) -> Void
    /// Вызывается при согласовании выбранного подмножества файлов (Этап 3).
    let onSelectionChanged: (@Sendable (_ fileCount: Int, _ totalBytes: UInt64) -> Void)?
    /// Вызывается ПОСЛЕ валидации `TRANSFER_COMPLETE_ACK` (для отправки `COMPLETE`).
    let onTransferComplete: @Sendable (_ ack: P2PTransferCompleteAckPayload) async throws -> Void

    init(
        onClaimRequired: @escaping @Sendable (_ resumeAuthKeyHex: String) async throws -> Void,
        onAuthRejected: @escaping @Sendable () async -> Void,
        onTransferStarted: @escaping @Sendable () async -> Void,
        onProgress: @escaping @Sendable (_ bytesSent: UInt64, _ totalBytes: UInt64) -> Void,
        onSelectionChanged: (@Sendable (_ fileCount: Int, _ totalBytes: UInt64) -> Void)? = nil,
        onTransferComplete: @escaping @Sendable (_ ack: P2PTransferCompleteAckPayload) async throws -> Void
    ) {
        self.onClaimRequired = onClaimRequired
        self.onAuthRejected = onAuthRejected
        self.onTransferStarted = onTransferStarted
        self.onProgress = onProgress
        self.onSelectionChanged = onSelectionChanged
        self.onTransferComplete = onTransferComplete
    }
}

/// Строгий линейный конечный автомат отправителя поверх `P2PDataChannelTransport` (DownDone-P2P-v1).
/// Обеспечивает:
/// - строгий взаимный E2E handshake (ECDH P-256 + HKDF-SHA256 + DTLS fingerprint binding + HMAC);
/// - единого владельца монотонного `sendSeq` (отклонение дублирующего `REQUEST_RANGE` во время стриминга);
/// - защиту от TOCTOU (`O_NOFOLLOW` + `fstat` проверка `(size, mtime, inode)` до/во время/после стриминга);
/// - честный backpressure по credit window и `transport.bufferedAmount`;
/// - проверку `tailHash` при resume с откатом к 0 при несовпадении.
actor P2PSenderProtocolSession {
    enum Phase: Equatable {
        case waitOpen
        case waitHelloReceiver
        case waitAuthReceiver
        case readyForRange
        case streaming(fileId: UInt32)
        case completed
        case failed
    }

    private let preparedShare: P2PPreparedShare
    private let sessionIdBytes: Data
    private let secretBytes: Data
    private let resumeTokenBytes: Data
    private let mode: UInt8
    private let transport: any P2PDataChannelTransport
    private let hooks: P2PSenderHooks

    private var phase: Phase = .waitOpen
    private var localFp: String?
    private var remoteFp: String?
    private var ephemeralPriv: P256.KeyAgreement.PrivateKey?
    private var ephemeralPub: Data?
    private var nonceS: Data?
    private var transcriptHash: Data?
    private var authKey: SymmetricKey?
    private var cipher: P2PSessionCipher?
    private var hasClaimedInitialSession = false
    private var isClaimingInitialSession = false

    // Состояние активного стриминга (единый владелец внутри actor)
    private var streamingTask: Task<Void, Never>?
    private var availableCredit: Int = 0
    private var creditWaiters: [CheckedContinuation<Void, Never>] = []
    private var bufferWaiters: [CheckedContinuation<Void, Never>] = []
    private var verifiedSentHashes: [UInt32: String] = [:]
    private var bytesSentByFile: [UInt32: UInt64] = [:]
    private var selectedFileIds: Set<UInt32>?
    private var lastError: Error?

    init(
        preparedShare: P2PPreparedShare,
        sessionIdBytes: Data,
        secretBytes: Data,
        resumeTokenBytes: Data,
        mode: UInt8,
        transport: any P2PDataChannelTransport,
        hooks: P2PSenderHooks,
        previouslyVerifiedHashes: [UInt32: String] = [:],
        previouslySelectedFileIds: Set<UInt32>? = nil
    ) {
        self.preparedShare = preparedShare
        self.sessionIdBytes = sessionIdBytes
        self.secretBytes = secretBytes
        self.resumeTokenBytes = resumeTokenBytes
        self.mode = mode
        self.transport = transport
        self.hooks = hooks
        self.verifiedSentHashes = previouslyVerifiedHashes
        self.selectedFileIds = previouslySelectedFileIds
        for (fid, _) in previouslyVerifiedHashes {
            if let snap = preparedShare.filesById[fid] {
                self.bytesSentByFile[fid] = snap.size
            }
        }
    }

    func setFingerprints(localSDP: String?, remoteSDP: String?) throws {
        if let localSDP {
            self.localFp = try P2PCrypto.extractDtlsFingerprint(sdp: localSDP)
        }
        if let remoteSDP {
            self.remoteFp = try P2PCrypto.extractDtlsFingerprint(sdp: remoteSDP)
        }
    }

    func currentVerifiedHashes() -> [UInt32: String] {
        verifiedSentHashes
    }

    func currentSelectedFileIds() -> Set<UInt32>? {
        selectedFileIds
    }

    func isCompleted() -> Bool {
        phase == .completed
    }

    func handleTransportOpen() async throws {
        guard phase == .waitOpen else { return }

        if localFp == nil, let sdp = transport.localSDP {
            localFp = try P2PCrypto.extractDtlsFingerprint(sdp: sdp)
        }
        if remoteFp == nil, let sdp = transport.remoteSDP {
            remoteFp = try P2PCrypto.extractDtlsFingerprint(sdp: sdp)
        }
        guard localFp != nil, remoteFp != nil else {
            throw P2PShareError.protocolError(
                L10n.t("Missing DTLS fingerprints when opening DataChannel")
            )
        }

        transport.setBufferedAmountLowThreshold(P2PShareConstants.bufferedLowThreshold)

        let kp = P2PCrypto.generateEphemeralKeyPair()
        let nonce = P2PCrypto.randomBytes(count: 32)
        self.ephemeralPriv = kp.privateKey
        self.ephemeralPub = kp.publicKeyBytes
        self.nonceS = nonce

        let hello = try P2PCrypto.encodeHello(
            type: P2PWire.msgHelloSender,
            mode: mode,
            publicKeyBytes: kp.publicKeyBytes,
            nonce: nonce
        )
        try transport.send(hello)
        phase = .waitHelloReceiver
    }

    func handleBufferedAmountLow() {
        let waiters = bufferWaiters
        bufferWaiters.removeAll()
        for w in waiters { w.resume() }
    }

    func handleIncomingMessage(_ data: Data) async throws {
        guard phase != .completed && phase != .failed else { return }

        switch phase {
        case .waitOpen:
            // На случай, если первое сообщение пришло в том же тике, что и open
            try await handleTransportOpen()
            try await handleIncomingMessage(data)

        case .waitHelloReceiver:
            let hello = try P2PCrypto.decodeHello(data, expectedType: P2PWire.msgHelloReceiver)
            guard hello.mode == mode else {
                throw P2PShareError.protocolError(L10n.t("HELLO_RECEIVER mode mismatch"))
            }
            guard let localFp, let remoteFp, let priv = ephemeralPriv, let pubS = ephemeralPub, let nonceS else {
                throw P2PShareError.protocolError(
                    L10n.t("Internal handshake state is not initialized")
                )
            }

            let tHash = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sessionIdBytes,
                mode: mode,
                fpSender: localFp,
                fpReceiver: remoteFp,
                pubSender: pubS,
                pubReceiver: hello.publicKeyBytes,
                nonceSender: nonceS,
                nonceReceiver: hello.nonce
            )
            let derived = try P2PCrypto.deriveHandshakeKeys(
                mode: mode,
                sessionIdBytes: sessionIdBytes,
                secretBytes: secretBytes,
                resumeTokenBytes: mode == P2PWire.modeResume ? resumeTokenBytes : nil,
                localPrivateKey: priv,
                remotePublicKeyBytes: hello.publicKeyBytes,
                transcriptHash: tHash
            )
            self.transcriptHash = tHash
            self.authKey = derived.authKey
            self.cipher = try P2PSessionCipher(
                sessionKey: derived.sessionKey,
                sessionIdBytes: sessionIdBytes,
                localRole: .sender,
                epoch: 0
            )
            self.ephemeralPriv = nil
            phase = .waitAuthReceiver

        case .waitAuthReceiver:
            guard let authKey, let transcriptHash, let cipher else {
                throw P2PShareError.protocolError(L10n.t("Missing handshake verification keys"))
            }
            let verified = P2PCrypto.verifyAuthMessage(
                authKey: authKey,
                transcriptHash: transcriptHash,
                expectedRole: .receiver,
                message: data
            )
            self.authKey = nil
            guard verified else {
                phase = .failed
                await hooks.onAuthRejected()
                throw P2PShareError.authFailed(
                    L10n.t("The receiver failed encryption key verification.")
                )
            }

            let authSender = P2PCrypto.computeAuthMessage(
                authKey: authKey,
                transcriptHash: transcriptHash,
                role: .sender
            )
            try transport.send(authSender)

            // MANIFEST (0x20): resumeToken включается СТРОГО только при mode == 0x01
            let wireManifest = P2PManifest(
                version: 1,
                shareName: preparedShare.manifest.shareName,
                totalSize: preparedShare.manifest.totalSize,
                isMultiFile: preparedShare.manifest.isMultiFile,
                files: preparedShare.manifest.files,
                supportsSelection: true,
                supportsThumbnails: true,
                resumeToken: mode == P2PWire.modeInitial ? P2PCrypto.bytesToHex(resumeTokenBytes) : nil
            )
            let manifestInner = try P2PCrypto.encodeJsonInner(P2PWire.innerManifest, payload: wireManifest)
            let manifestFrame = try cipher.encrypt(manifestInner)
            try transport.send(manifestFrame)

            // CLAIM и TRANSFER_STARTED отложены до REQUEST_RANGE / TRANSFER_COMPLETE_ACK,
            // чтобы падение получателя до сохранения p2p-resume не сжигало одноразовую ссылку.
            phase = .readyForRange

        case .readyForRange:
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
            let pt = try cipher.decrypt(data)
            guard let innerType = pt.first else {
                throw P2PShareError.protocolError(L10n.t("Empty encrypted message"))
            }
            if innerType == P2PWire.innerErrorAbort {
                let abort = try? P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerErrorAbort, as: P2PErrorAbortPayload.self)
                phase = .failed
                throw P2PShareError.protocolError(abort?.message ?? L10n.t("The receiver aborted the transfer"))
            }
            if innerType == P2PWire.innerSelectFiles {
                let req = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerSelectFiles, as: P2PSelectFilesPayload.self)
                try await handleSelectFiles(req)
                return
            }
            if innerType == P2PWire.innerRequestThumbnail {
                let req = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerRequestThumbnail, as: P2PRequestThumbnailPayload.self)
                try await handleRequestThumbnail(req)
                return
            }
            if innerType == P2PWire.innerRequestRange {
                let req = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerRequestRange, as: P2PRequestRangePayload.self)
                try await handleRequestRange(req)
                return
            }
            if innerType == P2PWire.innerCreditUpdate {
                // Поздний in-flight CREDIT_UPDATE от получателя может прийти уже после того,
                // как отправитель дослал последние чанки и перешёл в .readyForRange.
                let upd = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerCreditUpdate, as: P2PCreditUpdatePayload.self)
                guard upd.grantBytes > 0, preparedShare.filesById[upd.fileId] != nil else {
                    throw P2PShareError.protocolError(L10n.t("Invalid late CREDIT_UPDATE"))
                }
                return
            }
            if innerType == P2PWire.innerTransferCompleteAck {
                let ack = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerTransferCompleteAck, as: P2PTransferCompleteAckPayload.self)
                try await handleTransferCompleteAck(ack)
                return
            }
            throw P2PShareError.protocolError(
                L10n.f("Unexpected message type 0x%@ in readyForRange state", String(innerType, radix: 16))
            )

        case .streaming(let activeFileId):
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
            let pt = try cipher.decrypt(data)
            guard let innerType = pt.first else {
                throw P2PShareError.protocolError(L10n.t("Empty encrypted message"))
            }
            if innerType == P2PWire.innerErrorAbort {
                let abort = try? P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerErrorAbort, as: P2PErrorAbortPayload.self)
                abortStreaming()
                phase = .failed
                throw P2PShareError.protocolError(abort?.message ?? L10n.t("The receiver aborted the transfer"))
            }
            if innerType == P2PWire.innerCreditUpdate {
                let upd = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerCreditUpdate, as: P2PCreditUpdatePayload.self)
                guard upd.fileId == activeFileId, upd.grantBytes > 0 else {
                    let msg = L10n.t("Invalid CREDIT_UPDATE")
                    await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
                    throw P2PShareError.protocolError(msg)
                }
                let (nextCredit, overflow) = availableCredit.addingReportingOverflow(upd.grantBytes)
                availableCredit = overflow ? Int.max : nextCredit
                let waiters = creditWaiters
                creditWaiters.removeAll()
                for w in waiters { w.resume() }
                return
            }
            // КРИТИЧНО: запрещаем дублирующий REQUEST_RANGE во время активного стриминга
            // (предотвращает гонки и повторное использование nonce AES-GCM).
            if innerType == P2PWire.innerRequestRange {
                await sendAbortAndFail(
                    code: "PROTOCOL_ERROR",
                    message: L10n.t("Duplicate REQUEST_RANGE is not allowed during active file transfer")
                )
                throw P2PShareError.protocolError(
                    L10n.t("Rejected duplicate REQUEST_RANGE during active streaming")
                )
            }
            await sendAbortAndFail(
                code: "PROTOCOL_ERROR",
                message: L10n.f("Unexpected message 0x%@ during transfer", String(innerType, radix: 16))
            )
            throw P2PShareError.protocolError(L10n.t("Unexpected message during streaming"))

        case .completed, .failed:
            break
        }
    }

    func handleClosed() {
        abortStreaming()
    }

    func lastStreamingError() -> Error? {
        lastError
    }

    func waitForStreamingIfAny() async {
        if let task = streamingTask {
            await task.value
        }
    }

    private func ensureInitialSessionClaimedIfNeeded() async throws {
        guard mode == P2PWire.modeInitial, !hasClaimedInitialSession else { return }
        guard !isClaimingInitialSession else {
            throw P2PShareError.protocolError(
                L10n.t("Duplicate REQUEST_RANGE is not allowed during active file transfer")
            )
        }
        isClaimingInitialSession = true
        defer { isClaimingInitialSession = false }

        let resumeAuthKey = try P2PCrypto.deriveResumeAuthKey(resumeTokenBytes: resumeTokenBytes)
        let resumeAuthKeyHex = P2PCrypto.bytesToHex(resumeAuthKey)
        try await hooks.onClaimRequired(resumeAuthKeyHex)
        hasClaimedInitialSession = true
        await hooks.onTransferStarted()
    }

    private func effectiveTargetFiles() -> [P2PFileEntry] {
        guard let selectedFileIds else {
            return preparedShare.manifest.files
        }
        return preparedShare.manifest.files.filter { selectedFileIds.contains($0.id) }
    }

    private func effectiveTotalBytes() -> UInt64 {
        effectiveTargetFiles().reduce(UInt64(0)) { $0 + $1.size }
    }

    private func handleSelectFiles(_ req: P2PSelectFilesPayload) async throws {
        guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }

        if req.fileIds.isEmpty {
            let reject = P2PSelectAckPayload(
                ok: false,
                selectedCount: 0,
                totalSize: 0,
                reason: "Select at least one file."
            )
            try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
            return
        }

        var uniqueSet: Set<UInt32> = []
        var totalBytes: UInt64 = 0
        for fid in req.fileIds {
            guard uniqueSet.insert(fid).inserted else {
                let reject = P2PSelectAckPayload(
                    ok: false,
                    selectedCount: 0,
                    totalSize: 0,
                    reason: "Duplicate fileId in selection."
                )
                try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
                return
            }
            guard let snap = preparedShare.filesById[fid] else {
                let reject = P2PSelectAckPayload(
                    ok: false,
                    selectedCount: 0,
                    totalSize: 0,
                    reason: "Unknown fileId in selection."
                )
                try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
                return
            }
            let (nextTotal, overflow) = totalBytes.addingReportingOverflow(snap.size)
            guard !overflow else {
                let reject = P2PSelectAckPayload(
                    ok: false,
                    selectedCount: 0,
                    totalSize: 0,
                    reason: "Selection size overflow."
                )
                try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
                return
            }
            totalBytes = nextTotal
        }

        if let locked = selectedFileIds {
            guard locked == uniqueSet else {
                let reject = P2PSelectAckPayload(
                    ok: false,
                    selectedCount: locked.count,
                    totalSize: effectiveTotalBytes(),
                    reason: "File selection is already locked for this session."
                )
                try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
                return
            }
        } else if hasClaimedInitialSession {
            let reject = P2PSelectAckPayload(
                ok: false,
                selectedCount: preparedShare.manifest.files.count,
                totalSize: preparedShare.manifest.totalSize,
                reason: "File selection cannot be changed after transfer starts."
            )
            try sendEncrypted(P2PWire.innerSelectAck, payload: reject, cipher: cipher)
            return
        } else {
            selectedFileIds = uniqueSet
            hooks.onSelectionChanged?(uniqueSet.count, totalBytes)
            reportProgress()
        }

        let ack = P2PSelectAckPayload(
            ok: true,
            selectedCount: uniqueSet.count,
            totalSize: totalBytes,
            reason: nil
        )
        try sendEncrypted(P2PWire.innerSelectAck, payload: ack, cipher: cipher)
    }

    private func handleRequestThumbnail(_ req: P2PRequestThumbnailPayload) async throws {
        let maxSide = req.maxSide ?? 240
        let snapshot = preparedShare.filesById[req.fileId]
        let thumbData: Data? = if let snapshot {
            await Task.detached(priority: .utility) {
                P2PThumbnailGenerator.generateJPEGThumbnail(for: snapshot, maxSide: maxSide)
            }.value
        } else {
            nil
        }

        guard phase != .failed, phase != .completed, let cipher, transport.isOpen else {
            return
        }
        let inner = try P2PCrypto.encodeThumbnailDataInner(
            fileId: req.fileId,
            ok: thumbData != nil,
            mimeType: "image/jpeg",
            data: thumbData ?? Data()
        )
        let frame = try cipher.encrypt(inner)
        try transport.send(frame)
    }

    private func handleRequestRange(_ req: P2PRequestRangePayload) async throws {
        guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
        if let selectedFileIds, !selectedFileIds.contains(req.fileId) {
            let reject = P2PRangeAckPayload(
                fileId: req.fileId,
                ok: false,
                reason: "Requested file is not in selected subset",
                acceptedOffset: 0,
                chunkSize: P2PShareConstants.defaultChunkSize
            )
            try sendEncrypted(P2PWire.innerRangeAck, payload: reject, cipher: cipher)
            return
        }
        guard let snapshot = preparedShare.filesById[req.fileId] else {
            let reject = P2PRangeAckPayload(
                fileId: req.fileId,
                ok: false,
                reason: L10n.t("Unknown fileId"),
                acceptedOffset: 0,
                chunkSize: P2PShareConstants.defaultChunkSize
            )
            try sendEncrypted(P2PWire.innerRangeAck, payload: reject, cipher: cipher)
            return
        }
        guard req.offset <= snapshot.size, req.creditBytes > 0 else {
            let reject = P2PRangeAckPayload(
                fileId: req.fileId,
                ok: false,
                reason: L10n.t("Invalid offset or credit window"),
                acceptedOffset: 0,
                chunkSize: P2PShareConstants.defaultChunkSize
            )
            try sendEncrypted(P2PWire.innerRangeAck, payload: reject, cipher: cipher)
            return
        }

        try await ensureInitialSessionClaimedIfNeeded()
        guard phase == .readyForRange else {
            throw P2PShareError.cancelled
        }

        // Проверяем TOCTOU перед началом отправки
        let fd: Int32
        do {
            fd = try P2PFileManifestBuilder.openVerifiedReadDescriptor(for: snapshot)
        } catch {
            await sendAbortAndFail(code: "FILE_MODIFIED", message: error.localizedDescription)
            throw error
        }

        // Проверяем tailHash при offset > 0; при несовпадении откатываем acceptedOffset к 0
        var acceptedOffset: UInt64 = req.offset
        if req.offset > 0 {
            if let providedTail = req.tailHash?.lowercased(), P2PCrypto.isValidHex64(providedTail) {
                let expectedTail: String
                do {
                    expectedTail = try P2PFileManifestBuilder.computeTailHash(for: snapshot, offset: req.offset)
                } catch {
                    Darwin.close(fd)
                    await sendAbortAndFail(code: "FILE_MODIFIED", message: error.localizedDescription)
                    throw error
                }
                if expectedTail != providedTail {
                    acceptedOffset = 0
                }
            } else {
                acceptedOffset = 0
            }
        }

        let chunkSize = transport.effectiveChunkSize
        let ack = P2PRangeAckPayload(
            fileId: req.fileId,
            ok: true,
            reason: nil,
            acceptedOffset: acceptedOffset,
            chunkSize: chunkSize
        )
        try sendEncrypted(P2PWire.innerRangeAck, payload: ack, cipher: cipher)

        phase = .streaming(fileId: req.fileId)
        availableCredit = req.creditBytes
        bytesSentByFile[req.fileId] = acceptedOffset
        reportProgress()

        streamingTask = Task { [weak self] in
            guard let self else {
                Darwin.close(fd)
                return
            }
            await self.streamFile(
                fd: fd,
                snapshot: snapshot,
                acceptedOffset: acceptedOffset,
                chunkSize: chunkSize
            )
        }
    }

    private func streamFile(
        fd: Int32,
        snapshot: P2PFileSnapshot,
        acceptedOffset: UInt64,
        chunkSize: Int
    ) async {
        defer { Darwin.close(fd) }

        do {
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }

            var hasher = SHA256()

            // Если возобновление с acceptedOffset > 0, хешируем префикс [0..<acceptedOffset]
            if acceptedOffset > 0 {
                guard lseek(fd, 0, SEEK_SET) == 0 else {
                    throw P2PShareError.ioError(
                        L10n.t("Failed to seek to the beginning of the file")
                    )
                }
                var remainingPrefix = acceptedOffset
                var preBuf = [UInt8](repeating: 0, count: 262_144)
                while remainingPrefix > 0 {
                    try Task.checkCancellation()
                    let toRead = Int(min(UInt64(preBuf.count), remainingPrefix))
                    let n = preBuf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.read(fd, base, toRead)
                    }
                    if n <= 0 {
                        throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
                    }
                    preBuf.withUnsafeBytes { raw in
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
                    }
                    remainingPrefix -= UInt64(n)
                }
            }

            var currentOffset = acceptedOffset
            var chunkBuf = [UInt8](repeating: 0, count: chunkSize)
            var chunksSinceStatCheck = 0

            while currentOffset < snapshot.size {
                try Task.checkCancellation()
                guard case .streaming(let activeId) = phase, activeId == snapshot.fileId else {
                    return
                }

                let remaining = snapshot.size - currentOffset
                let desired = Int(min(UInt64(chunkSize), remaining))

                // Ждём кредит от получателя
                while availableCredit < desired {
                    try Task.checkCancellation()
                    guard case .streaming(let activeId) = phase, activeId == snapshot.fileId, transport.isOpen else {
                        return
                    }
                    await withCheckedContinuation { cont in
                        creditWaiters.append(cont)
                    }
                }
                try Task.checkCancellation()
                guard case .streaming(let activeId) = phase, activeId == snapshot.fileId, transport.isOpen else {
                    return
                }

                // Ждём освобождения буфера SCTP DataChannel (backpressure)
                while transport.bufferedAmount >= P2PShareConstants.bufferedHighWater {
                    try Task.checkCancellation()
                    guard case .streaming(let activeId) = phase, activeId == snapshot.fileId, transport.isOpen else {
                        return
                    }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                try Task.checkCancellation()
                guard case .streaming(let activeId) = phase, activeId == snapshot.fileId, transport.isOpen else {
                    return
                }

                // Периодическая TOCTOU-проверка во время длительного стриминга
                if chunksSinceStatCheck >= 64 {
                    try P2PFileManifestBuilder.verifyDescriptor(fd, against: snapshot)
                    chunksSinceStatCheck = 0
                }

                var readBytes = 0
                while readBytes < desired {
                    let n = chunkBuf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.read(fd, base.advanced(by: readBytes), desired - readBytes)
                    }
                    if n <= 0 {
                        throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
                    }
                    readBytes += n
                }

                let payload = Data(chunkBuf[0..<readBytes])
                hasher.update(data: payload)

                let inner = P2PCrypto.encodeChunkInner(fileId: snapshot.fileId, offset: currentOffset, payload: payload)
                let frame = try cipher.encrypt(inner)
                try transport.send(frame)

                availableCredit -= readBytes
                currentOffset += UInt64(readBytes)
                chunksSinceStatCheck += 1
                bytesSentByFile[snapshot.fileId] = currentOffset
                reportProgress()
            }

            // Финальная TOCTOU-проверка перед FILE_COMPLETE
            try P2PFileManifestBuilder.verifyDescriptor(fd, against: snapshot)
            let sha256Hex = P2PCrypto.bytesToHex(Data(hasher.finalize()))
            verifiedSentHashes[snapshot.fileId] = sha256Hex

            let completePayload = P2PFileCompletePayload(
                fileId: snapshot.fileId,
                totalBytes: snapshot.size,
                sha256: sha256Hex
            )
            try sendEncrypted(P2PWire.innerFileComplete, payload: completePayload, cipher: cipher)
            phase = .readyForRange
            streamingTask = nil
        } catch is CancellationError {
            streamingTask = nil
        } catch {
            lastError = error
            streamingTask = nil
            await sendAbortAndFail(code: "TRANSFER_ERROR", message: error.localizedDescription)
        }
    }

    private func handleTransferCompleteAck(_ ack: P2PTransferCompleteAckPayload) async throws {
        guard ack.mode == "disk_saved" || ack.mode == "opfs_verified" else {
            throw P2PShareError.protocolError(
                L10n.f("Invalid TRANSFER_COMPLETE_ACK mode: %@", ack.mode)
            )
        }
        let targetFiles = effectiveTargetFiles()
        guard ack.verifiedFiles.count == targetFiles.count else {
            throw P2PShareError.protocolError(
                L10n.t("Verified file count does not match the manifest")
            )
        }
        var byId: [UInt32: P2PVerifiedFile] = [:]
        for vf in ack.verifiedFiles {
            byId[vf.fileId] = vf
        }
        for file in targetFiles {
            guard let vf = byId[file.id],
                  vf.size == file.size,
                  P2PCrypto.isValidHex64(vf.sha256) else {
                throw P2PShareError.protocolError(
                    L10n.f("Verified file mismatch for id=%llu", UInt64(file.id))
                )
            }
            guard let expectedHash = verifiedSentHashes[file.id] else {
                throw P2PShareError.protocolError(
                    L10n.f(
                        "Premature TRANSFER_COMPLETE_ACK: file id=%llu has not been transferred yet",
                        UInt64(file.id)
                    )
                )
            }
            guard vf.sha256.lowercased() == expectedHash.lowercased() else {
                throw P2PShareError.sha256Mismatch(file.relPath)
            }
        }
        try await ensureInitialSessionClaimedIfNeeded()
        guard phase == .readyForRange else {
            throw P2PShareError.cancelled
        }
        phase = .completed
        try await hooks.onTransferComplete(ack)
    }

    private func sendEncrypted<T: Encodable>(_ innerType: UInt8, payload: T, cipher: P2PSessionCipher) throws {
        let inner = try P2PCrypto.encodeJsonInner(innerType, payload: payload)
        let frame = try cipher.encrypt(inner)
        try transport.send(frame)
    }

    private func sendAbortAndFail(code: String, message: String) async {
        abortStreaming()
        if let cipher, transport.isOpen {
            let abort = P2PErrorAbortPayload(code: code, message: String(message.prefix(200)))
            if let inner = try? P2PCrypto.encodeJsonInner(P2PWire.innerErrorAbort, payload: abort),
               let frame = try? cipher.encrypt(inner) {
                try? transport.send(frame)
            }
        }
        phase = .failed
    }

    private func abortStreaming() {
        streamingTask?.cancel()
        streamingTask = nil
        let cWaiters = creditWaiters
        creditWaiters.removeAll()
        for w in cWaiters { w.resume() }
        let bWaiters = bufferWaiters
        bufferWaiters.removeAll()
        for w in bWaiters { w.resume() }
    }

    private func reportProgress() {
        let targetIds = Set(effectiveTargetFiles().map(\.id))
        let sent = bytesSentByFile.reduce(UInt64(0)) { acc, pair in
            targetIds.contains(pair.key) ? acc + pair.value : acc
        }
        hooks.onProgress(sent, effectiveTotalBytes())
    }
}

/// Состояние возобновляемого получения на диске (хранится только в приватном файле 0600, никогда в истории).
struct P2PReceiverResumeState: Codable, Equatable, Sendable {
    let jobID: UUID
    let sessionId: String
    let baseURLString: String
    let secretString: String
    let resumeTokenHex: String
    let manifest: P2PManifest
    var currentFileIndex: Int
    var currentFileOffset: UInt64
    var completedFiles: [P2PVerifiedFile]
    let stagingRootPath: String
    let destinationDirectoryPath: String
    let allowOverwrite: Bool
    var expiresAt: Date
}

struct P2PReceiverHooks: Sendable {
    let onManifestReceived: @Sendable (_ manifest: P2PManifest, _ resumeTokenBytes: Data?) async throws -> Void
    let onStateCheckpoint: @Sendable (_ fileIndex: Int, _ offset: UInt64, _ completedFiles: [P2PVerifiedFile]) async -> Void
    let onProgress: @Sendable (_ bytesReceived: UInt64, _ totalBytes: UInt64, _ stage: DownloadStage) -> Void
    let onBeforeCompleteAck: @Sendable (_ manifest: P2PManifest, _ verifiedFiles: [P2PVerifiedFile]) async throws -> Void
}

/// Строгий линейный конечный автомат получателя поверх `P2PDataChannelTransport` (DownDone-P2P-v1).
/// Пишет файлы потоково в `.part` на диск, проверяет `P2PPathPolicy`, свободное место, SHA-256 и
/// отправляет `TRANSFER_COMPLETE_ACK { mode: "disk_saved" }` ТОЛЬКО после `fsync` и переноса на диск.
actor P2PReceiverProtocolSession {
    enum Phase: Equatable {
        case waitOpen
        case waitHelloSender
        case waitAuthSender
        case waitManifest
        case waitRangeAck
        case receiving
        case completed
        case failed
    }

    static let checkpointIntervalBytes: UInt64 = 512 * 1024
    static let checkpointIntervalSeconds: TimeInterval = 2.0

    private let sessionIdBytes: Data
    private let secretBytes: Data
    private var resumeTokenBytes: Data?
    private let mode: UInt8
    private let stagingRootURL: URL
    private let transport: any P2PDataChannelTransport
    private let hooks: P2PReceiverHooks

    private var phase: Phase = .waitOpen
    private var localFp: String?
    private var remoteFp: String?
    private var ephemeralPriv: P256.KeyAgreement.PrivateKey?
    private var ephemeralPub: Data?
    private var nonceR: Data?
    private var transcriptHash: Data?
    private var authKey: SymmetricKey?
    private var cipher: P2PSessionCipher?

    private var manifest: P2PManifest?
    private var currentFileIndex: Int
    private var expectedFileOffset: UInt64
    private var requestedOffset: UInt64 = 0
    private var verifiedFiles: [P2PVerifiedFile]
    private var completedBytesBeforeCurrentFile: UInt64 = 0

    private var activeFd: Int32 = -1
    private var outstandingCredit: Int = 0
    private var ungrantedFlushedBytes: Int = 0
    private var checkpointBytesAccum: UInt64 = 0
    private var lastCheckpointAt: Date = Date()

    init(
        sessionIdBytes: Data,
        secretBytes: Data,
        mode: UInt8,
        stagingRootURL: URL,
        transport: any P2PDataChannelTransport,
        hooks: P2PReceiverHooks,
        resumeTokenBytes: Data? = nil,
        existingManifest: P2PManifest? = nil,
        startFileIndex: Int = 0,
        startFileOffset: UInt64 = 0,
        completedFiles: [P2PVerifiedFile] = []
    ) {
        self.sessionIdBytes = sessionIdBytes
        self.secretBytes = secretBytes
        self.mode = mode
        self.stagingRootURL = stagingRootURL
        self.transport = transport
        self.hooks = hooks
        self.resumeTokenBytes = resumeTokenBytes
        self.manifest = existingManifest
        self.currentFileIndex = startFileIndex
        self.expectedFileOffset = startFileOffset
        self.verifiedFiles = completedFiles
        self.completedBytesBeforeCurrentFile = completedFiles.reduce(UInt64(0)) { $0 + $1.size }
    }

    deinit {
        if activeFd >= 0 {
            Darwin.close(activeFd)
        }
    }

    func setFingerprints(localSDP: String?, remoteSDP: String?) throws {
        if let localSDP {
            self.localFp = try P2PCrypto.extractDtlsFingerprint(sdp: localSDP)
        }
        if let remoteSDP {
            self.remoteFp = try P2PCrypto.extractDtlsFingerprint(sdp: remoteSDP)
        }
    }

    func currentManifest() -> P2PManifest? { manifest }
    func currentResumeToken() -> Data? { resumeTokenBytes }
    func isCompleted() -> Bool { phase == .completed }
    func currentProgressState() -> (fileIndex: Int, offset: UInt64, completedFiles: [P2PVerifiedFile]) {
        (currentFileIndex, expectedFileOffset, verifiedFiles)
    }

    func handleTransportOpen() async throws {
        guard phase == .waitOpen else { return }
        if localFp == nil, let sdp = transport.localSDP {
            localFp = try P2PCrypto.extractDtlsFingerprint(sdp: sdp)
        }
        if remoteFp == nil, let sdp = transport.remoteSDP {
            remoteFp = try P2PCrypto.extractDtlsFingerprint(sdp: sdp)
        }
        guard localFp != nil, remoteFp != nil else {
            throw P2PShareError.protocolError(
                L10n.t("Missing DTLS fingerprints when opening DataChannel")
            )
        }

        let kp = P2PCrypto.generateEphemeralKeyPair()
        let nonce = P2PCrypto.randomBytes(count: 32)
        self.ephemeralPriv = kp.privateKey
        self.ephemeralPub = kp.publicKeyBytes
        self.nonceR = nonce

        let hello = try P2PCrypto.encodeHello(
            type: P2PWire.msgHelloReceiver,
            mode: mode,
            publicKeyBytes: kp.publicKeyBytes,
            nonce: nonce
        )
        try transport.send(hello)
        phase = .waitHelloSender
    }

    func handleIncomingMessage(_ data: Data) async throws {
        guard phase != .completed && phase != .failed else { return }

        switch phase {
        case .waitOpen:
            try await handleTransportOpen()
            try await handleIncomingMessage(data)

        case .waitHelloSender:
            let hello = try P2PCrypto.decodeHello(data, expectedType: P2PWire.msgHelloSender)
            guard hello.mode == mode else {
                throw P2PShareError.protocolError(L10n.t("HELLO_SENDER mode mismatch"))
            }
            guard let localFp, let remoteFp, let priv = ephemeralPriv, let pubR = ephemeralPub, let nonceR else {
                throw P2PShareError.protocolError(
                    L10n.t("Internal handshake state is not initialized")
                )
            }

            let tHash = try P2PCrypto.computeTranscriptHash(
                sessionIdBytes: sessionIdBytes,
                mode: mode,
                fpSender: remoteFp,
                fpReceiver: localFp,
                pubSender: hello.publicKeyBytes,
                pubReceiver: pubR,
                nonceSender: hello.nonce,
                nonceReceiver: nonceR
            )
            let derived = try P2PCrypto.deriveHandshakeKeys(
                mode: mode,
                sessionIdBytes: sessionIdBytes,
                secretBytes: secretBytes,
                resumeTokenBytes: mode == P2PWire.modeResume ? resumeTokenBytes : nil,
                localPrivateKey: priv,
                remotePublicKeyBytes: hello.publicKeyBytes,
                transcriptHash: tHash
            )
            self.transcriptHash = tHash
            self.authKey = derived.authKey
            self.cipher = try P2PSessionCipher(
                sessionKey: derived.sessionKey,
                sessionIdBytes: sessionIdBytes,
                localRole: .receiver,
                epoch: 0
            )
            self.ephemeralPriv = nil

            let authReceiver = P2PCrypto.computeAuthMessage(
                authKey: derived.authKey,
                transcriptHash: tHash,
                role: .receiver
            )
            try transport.send(authReceiver)
            phase = .waitAuthSender

        case .waitAuthSender:
            guard let authKey, let transcriptHash else {
                throw P2PShareError.protocolError(L10n.t("Missing AUTH_SENDER verification key"))
            }
            let ok = P2PCrypto.verifyAuthMessage(
                authKey: authKey,
                transcriptHash: transcriptHash,
                expectedRole: .sender,
                message: data
            )
            self.authKey = nil
            guard ok else {
                phase = .failed
                throw P2PShareError.authFailed(
                    L10n.t("Sender authentication failed. Check that the link is complete.")
                )
            }
            phase = .waitManifest

        case .waitManifest:
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
            let pt = try cipher.decrypt(data)
            try await checkRemoteAbort(pt)
            let rawManifest = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerManifest, as: P2PManifest.self)
            let (validated, tokenBytes) = try P2PCrypto.validateManifest(rawManifest, mode: mode)

            if mode == P2PWire.modeInitial {
                self.manifest = validated
                self.resumeTokenBytes = tokenBytes
            } else {
                guard let prev = self.manifest,
                      prev.totalSize == validated.totalSize,
                      prev.files.count == validated.files.count,
                      prev.files == validated.files else {
                    let msg = L10n.t("Resume manifest does not match the original.")
                    await sendAbortAndFail(code: "MANIFEST_MISMATCH", message: msg)
                    throw P2PShareError.protocolError(msg)
                }
            }

            // Проверяем свободное место на диске перед началом записи
            try verifyAvailableDiskSpace(for: validated)
            try await hooks.onManifestReceived(validated, tokenBytes)

            if currentFileIndex >= validated.files.count {
                try await finalizeAllFilesAndAck(manifest: validated)
                return
            }
            try await requestCurrentFile()

        case .waitRangeAck:
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
            let pt = try cipher.decrypt(data)
            try await checkRemoteAbort(pt)
            let ack = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerRangeAck, as: P2PRangeAckPayload.self)
            try await handleRangeAck(ack)

        case .receiving:
            guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
            let pt = try cipher.decrypt(data)
            try await checkRemoteAbort(pt)
            guard let innerType = pt.first else {
                throw P2PShareError.protocolError(L10n.t("Empty message"))
            }
            if innerType == P2PWire.innerChunk {
                try await handleChunk(pt)
                return
            }
            if innerType == P2PWire.innerFileComplete {
                let complete = try P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerFileComplete, as: P2PFileCompletePayload.self)
                try await handleFileComplete(complete)
                return
            }
            await sendAbortAndFail(
                code: "PROTOCOL_ERROR",
                message: L10n.t("Unexpected message type in receiving state")
            )
            throw P2PShareError.protocolError(
                L10n.f("Unexpected message type 0x%@", String(innerType, radix: 16))
            )

        case .completed, .failed:
            break
        }
    }

    func flushAndCloseOpenFile() {
        if activeFd >= 0 {
            _ = fsync(activeFd)
            Darwin.close(activeFd)
            activeFd = -1
        }
    }

    func stagingFileURL(for entry: P2PFileEntry) throws -> URL {
        try P2PPathPolicy.safeDestinationURL(root: stagingRootURL, relPath: entry.relPath)
    }

    private func verifyAvailableDiskSpace(for manifest: P2PManifest) throws {
        let alreadyOnDisk = completedBytesBeforeCurrentFile + expectedFileOffset
        let remaining = manifest.totalSize > alreadyOnDisk ? manifest.totalSize - alreadyOnDisk : 0
        let headroom: UInt64 = 16 * 1024 * 1024
        let required = remaining.addingReportingOverflow(headroom).overflow ? remaining : remaining + headroom

        let probeURL = stagingRootURL.deletingLastPathComponent()
        if let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let cap = values.volumeAvailableCapacityForImportantUsage, cap > 0 {
                if UInt64(cap) < required {
                    throw P2PShareError.insufficientDiskSpace(required: required, available: UInt64(cap))
                }
            } else if let cap = values.volumeAvailableCapacity, cap > 0 {
                if UInt64(cap) < required {
                    throw P2PShareError.insufficientDiskSpace(required: required, available: UInt64(cap))
                }
            }
        }
    }

    private func requestCurrentFile() async throws {
        guard let manifest, let cipher else {
            throw P2PShareError.protocolError(L10n.t("Manifest or cipher is not initialized"))
        }
        let file = manifest.files[currentFileIndex]
        let partURL = try stagingFileURL(for: file)

        var reqOffset = expectedFileOffset
        var tailHash: String?
        if reqOffset > 0 {
            if FileManager.default.fileExists(atPath: partURL.path),
               let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               let diskSize = attrs[.size] as? NSNumber,
               diskSize.uint64Value >= reqOffset {
                tailHash = try? P2PFileManifestBuilder.computeLocalTailHash(
                    fileURL: partURL,
                    offset: reqOffset,
                    tailLength: P2PShareConstants.tailHashLength
                )
            }
            if tailHash == nil {
                reqOffset = 0
                expectedFileOffset = 0
            }
        }

        requestedOffset = reqOffset
        outstandingCredit = P2PShareConstants.creditWindowBytes
        ungrantedFlushedBytes = 0
        phase = .waitRangeAck

        let req = P2PRequestRangePayload(
            fileId: file.id,
            offset: reqOffset,
            tailHash: tailHash,
            creditBytes: P2PShareConstants.creditWindowBytes
        )
        let inner = try P2PCrypto.encodeJsonInner(P2PWire.innerRequestRange, payload: req)
        try transport.send(try cipher.encrypt(inner))
    }

    private func handleRangeAck(_ ack: P2PRangeAckPayload) async throws {
        guard let manifest else { throw P2PShareError.protocolError(L10n.t("Manifest not received")) }
        let file = manifest.files[currentFileIndex]
        guard ack.fileId == file.id else {
            let msg = L10n.t("fileId mismatch in RANGE_ACK")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard ack.ok else {
            phase = .failed
            throw P2PShareError.protocolError(ack.reason ?? L10n.t("Sender rejected RANGE_ACK"))
        }
        guard ack.acceptedOffset <= requestedOffset, ack.acceptedOffset <= file.size else {
            let msg = L10n.t("Invalid acceptedOffset in RANGE_ACK")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard ack.chunkSize > 0, ack.chunkSize <= 4 * 1024 * 1024 else {
            let msg = L10n.t("Invalid chunkSize in RANGE_ACK")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }

        expectedFileOffset = ack.acceptedOffset

        let partURL = try stagingFileURL(for: file)
        try FileManager.default.createDirectory(
            at: partURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        flushAndCloseOpenFile()
        let fd = Darwin.open(partURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw P2PShareError.ioError(
                L10n.f("Failed to open temporary file \"%@\"", file.relPath)
            )
        }
        guard ftruncate(fd, off_t(ack.acceptedOffset)) == 0,
              lseek(fd, off_t(ack.acceptedOffset), SEEK_SET) == off_t(ack.acceptedOffset) else {
            Darwin.close(fd)
            throw P2PShareError.ioError(
                L10n.f("Failed to seek to offset %llu for \"%@\"", ack.acceptedOffset, file.relPath)
            )
        }
        activeFd = fd
        checkpointBytesAccum = 0
        lastCheckpointAt = Date()
        phase = .receiving
        hooks.onProgress(completedBytesBeforeCurrentFile + expectedFileOffset, manifest.totalSize, .downloading)
    }

    private func handleChunk(_ pt: Data) async throws {
        guard let manifest, let cipher else {
            throw P2PShareError.protocolError(L10n.t("No active manifest"))
        }
        let file = manifest.files[currentFileIndex]
        let chunk = try P2PCrypto.decodeChunkInner(pt)

        guard chunk.length > 0, !chunk.payload.isEmpty else {
            let msg = L10n.t("Received empty data chunk (0 bytes)")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard chunk.fileId == file.id else {
            let msg = L10n.t("Invalid fileId in CHUNK")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard chunk.offset == expectedFileOffset else {
            let msg = L10n.t("Out-of-order CHUNK offset")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        let (endOffset, overflow) = chunk.offset.addingReportingOverflow(UInt64(chunk.length))
        guard !overflow, endOffset <= file.size else {
            let msg = L10n.t("CHUNK exceeds file size")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard Int(chunk.length) <= outstandingCredit else {
            let msg = L10n.t("Credit window exceeded")
            await sendAbortAndFail(code: "FLOW_CONTROL_VIOLATION", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard activeFd >= 0 else {
            throw P2PShareError.ioError(L10n.t("File descriptor is closed"))
        }

        outstandingCredit -= Int(chunk.length)

        // Записываем на диск
        try writeAll(fd: activeFd, data: chunk.payload)

        expectedFileOffset += UInt64(chunk.length)
        ungrantedFlushedBytes += Int(chunk.length)
        checkpointBytesAccum += UInt64(chunk.length)

        hooks.onProgress(completedBytesBeforeCurrentFile + expectedFileOffset, manifest.totalSize, .downloading)

        let now = Date()
        if checkpointBytesAccum >= Self.checkpointIntervalBytes
            || now.timeIntervalSince(lastCheckpointAt) >= Self.checkpointIntervalSeconds {
            checkpointBytesAccum = 0
            lastCheckpointAt = now
            await hooks.onStateCheckpoint(currentFileIndex, expectedFileOffset, verifiedFiles)
        }

        // Пополняем кредит ПОСЛЕ записи на диск
        if ungrantedFlushedBytes >= P2PShareConstants.creditGrantThreshold && expectedFileOffset < file.size {
            let grant = ungrantedFlushedBytes
            ungrantedFlushedBytes = 0
            outstandingCredit += grant
            let upd = P2PCreditUpdatePayload(fileId: file.id, grantBytes: grant)
            let inner = try P2PCrypto.encodeJsonInner(P2PWire.innerCreditUpdate, payload: upd)
            try transport.send(try cipher.encrypt(inner))
        }
    }

    private func handleFileComplete(_ payload: P2PFileCompletePayload) async throws {
        guard let manifest else { throw P2PShareError.protocolError(L10n.t("No manifest")) }
        let file = manifest.files[currentFileIndex]

        guard payload.fileId == file.id else {
            let msg = L10n.t("Invalid fileId in FILE_COMPLETE")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard payload.totalBytes == file.size, expectedFileOffset == file.size else {
            let msg = L10n.t("Received file size does not match the manifest")
            await sendAbortAndFail(code: "SIZE_MISMATCH", message: msg)
            throw P2PShareError.protocolError(msg)
        }
        guard P2PCrypto.isValidHex64(payload.sha256) else {
            let msg = L10n.t("Invalid SHA-256 from sender")
            await sendAbortAndFail(code: "PROTOCOL_ERROR", message: msg)
            throw P2PShareError.protocolError(msg)
        }

        hooks.onProgress(completedBytesBeforeCurrentFile + file.size, manifest.totalSize, .verifying)

        // Синхронизируем файл на диск и проверяем SHA-256 с диска
        flushAndCloseOpenFile()
        let partURL = try stagingFileURL(for: file)
        let computedHash = try P2PFileManifestBuilder.computeFileSHA256(fileURL: partURL)
        guard computedHash == payload.sha256.lowercased() else {
            await sendAbortAndFail(
                code: "SHA256_MISMATCH",
                message: L10n.f("SHA-256 mismatch for %@", file.relPath)
            )
            throw P2PShareError.sha256Mismatch(file.relPath)
        }

        verifiedFiles.append(P2PVerifiedFile(fileId: file.id, size: file.size, sha256: computedHash))
        completedBytesBeforeCurrentFile += file.size
        currentFileIndex += 1
        expectedFileOffset = 0
        requestedOffset = 0
        checkpointBytesAccum = 0
        lastCheckpointAt = Date()
        await hooks.onStateCheckpoint(currentFileIndex, 0, verifiedFiles)

        if currentFileIndex < manifest.files.count {
            try await requestCurrentFile()
            return
        }

        try await finalizeAllFilesAndAck(manifest: manifest)
    }

    private func finalizeAllFilesAndAck(manifest: P2PManifest) async throws {
        guard let cipher else { throw P2PShareError.protocolError(L10n.t("Missing session cipher")) }
        // Перемещаем проверенные файлы в итоговый путь ДО отправки TRANSFER_COMPLETE_ACK
        try await hooks.onBeforeCompleteAck(manifest, verifiedFiles)

        let ack = P2PTransferCompleteAckPayload(mode: "disk_saved", verifiedFiles: verifiedFiles)
        let inner = try P2PCrypto.encodeJsonInner(P2PWire.innerTransferCompleteAck, payload: ack)
        try transport.send(try cipher.encrypt(inner))
        phase = .completed
        await transport.waitForDrain(timeoutSeconds: 1.5)
    }

    private func checkRemoteAbort(_ pt: Data) async throws {
        guard pt.first == P2PWire.innerErrorAbort else { return }
        let abort = try? P2PCrypto.decodeJsonInner(pt, expectedType: P2PWire.innerErrorAbort, as: P2PErrorAbortPayload.self)
        flushAndCloseOpenFile()
        phase = .failed
        throw P2PShareError.protocolError(abort?.message ?? L10n.t("The sender aborted the transfer."))
    }

    private func sendAbortAndFail(code: String, message: String) async {
        flushAndCloseOpenFile()
        if let cipher, transport.isOpen {
            let abort = P2PErrorAbortPayload(code: code, message: String(message.prefix(200)))
            if let inner = try? P2PCrypto.encodeJsonInner(P2PWire.innerErrorAbort, payload: abort),
               let frame = try? cipher.encrypt(inner) {
                try? transport.send(frame)
            }
        }
        phase = .failed
    }

    private func writeAll(fd: Int32, data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 {
                    throw P2PShareError.ioError(
                        L10n.f("Disk write error (errno=%lld)", Int64(errno))
                    )
                }
                written += n
            }
        }
    }
}
