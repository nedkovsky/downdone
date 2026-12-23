import Combine
import Foundation

/// Менеджер исходящих одноразовых P2P-раздач («Поделиться»).
/// Работает независимо от слотов `DownloadManager` и удерживает `SleepPreventer`,
/// пока активна хотя бы одна сессия (ожидание, рукопожатие, передача или окно resume 6 ч).
/// Никогда не логирует `#secret`, `senderToken` или `resumeToken`.
@MainActor
final class P2PShareSessionManager: ObservableObject {
    @Published private(set) var sessions: [P2PShareSessionItem] = []
    @Published private(set) var isCreating = false
    @Published var lastError: String?

    private let baseURL: URL
    private let transportFactory: P2PTransportFactory
    private let urlSession: URLSession?
    private let sleepPreventer = SleepPreventer()
    private var runners: [UUID: SenderSessionRunner] = [:]

    init(
        baseURL: URL = P2PSignalingClient.defaultBaseURL(),
        transportFactory: @escaping P2PTransportFactory = P2PDefaultTransport.makeTransport,
        urlSession: URLSession? = nil
    ) {
        self.baseURL = baseURL
        self.transportFactory = transportFactory
        self.urlSession = urlSession
    }

    var activeSessionsCount: Int {
        sessions.filter { $0.state.isActive }.count
    }

    var isSleepPrevented: Bool {
        sleepPreventer.isActive
    }

    /// Создаёт новую одноразовую P2P-ссылку для выбранных файлов/папок и запускает
    /// фоновое ожидание получателя на сервере сигналинга.
    @discardableResult
    func createShare(from urls: [URL], durationHours: Int? = nil) async throws -> P2PShareSessionItem {
        guard !urls.isEmpty else {
            throw P2PShareError.ioError(L10n.t("Select at least one file or folder."))
        }
        isCreating = true
        lastError = nil
        defer { isCreating = false }

        // Строим неизменяемый манифест вне MainActor, чтобы не блокировать UI на больших папках.
        let prepared = try await Task.detached(priority: .userInitiated) {
            try P2PFileManifestBuilder.build(from: urls)
        }.value

        let restClient = P2PSignalingClient(baseURL: baseURL, urlSession: urlSession)
        let secretBytes = P2PCrypto.randomBytes(count: 32)
        let created = try await restClient.createSession(secretBytes: secretBytes, durationHours: durationHours)
        let sessionIdBytes = try P2PCrypto.base64UrlDecode(created.sessionId)
        guard sessionIdBytes.count == 16 else {
            throw P2PShareError.signalingFailed(
                code: "INVALID_RESPONSE",
                message: L10n.t("The server returned an invalid session ID.")
            )
        }

        let resumeTokenBytes = P2PCrypto.randomBytes(count: 32)
        let secretString = P2PCrypto.base64UrlEncode(secretBytes)
        let link = P2PShareLink(
            sessionId: created.sessionId,
            sessionIdBytes: sessionIdBytes,
            secretString: secretString,
            secretBytes: secretBytes,
            baseURL: baseURL
        )

        let id = UUID()
        let item = P2PShareSessionItem(
            id: id,
            sessionId: created.sessionId,
            shareName: prepared.manifest.shareName,
            fileCount: prepared.manifest.files.count,
            totalSize: prepared.manifest.totalSize,
            bytesSent: 0,
            speedBytesPerSec: nil,
            shareableURL: link.shareableURL,
            redactedURL: link.redactedURL,
            state: .waitingForReceiver,
            createdAt: Date(),
            idleExpiresAt: created.idleExpiresAt,
            resumeExpiresAt: nil,
            errorMessage: nil,
            sourceURLs: urls,
            durationHours: durationHours,
            isUnlimited: created.isUnlimited
        )

        sessions.insert(item, at: 0)
        updateSleepAssertion()

        let runner = SenderSessionRunner(
            id: id,
            preparedShare: prepared,
            link: link,
            senderToken: created.senderToken,
            resumeTokenBytes: resumeTokenBytes,
            resumeWindowSeconds: created.resumeWindowSeconds.map(TimeInterval.init),
            isUnlimited: created.isUnlimited,
            baseURL: baseURL,
            transportFactory: transportFactory,
            urlSession: urlSession,
            onUpdate: { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.apply(update, to: id)
                }
            }
        )
        runners[id] = runner
        await runner.start()
        return item
    }

    /// Отзывает одноразовую ссылку локально и на сервере сигналинга.
    func revoke(sessionID: UUID) async {
        guard let runner = runners.removeValue(forKey: sessionID) else {
            updateSession(sessionID) { item in
                if item.state.isActive {
                    item.state = .revoked
                    item.speedBytesPerSec = nil
                }
            }
            updateSleepAssertion()
            return
        }

        updateSession(sessionID) { item in
            item.state = .revoked
            item.speedBytesPerSec = nil
            item.errorMessage = nil
        }
        updateSleepAssertion()
        await runner.revoke()
    }

    /// Продлевает окно возобновления (+6 ч) на сервере для прерванной/занятой раздачи, сохраняя ту же ссылку.
    @discardableResult
    func extendResumeWindow(sessionID: UUID) async -> Bool {
        guard let runner = runners[sessionID] else { return false }
        return await runner.extendResumeWindow()
    }

    /// Пересоздаёт раздачу для тех же исходных файлов с новой одноразовой ссылкой.
    @discardableResult
    func restartShare(sessionID: UUID) async throws -> P2PShareSessionItem {
        guard let existing = sessions.first(where: { $0.id == sessionID }),
              !existing.sourceURLs.isEmpty else {
            throw P2PShareError.ioError(L10n.t("Source files are no longer available."))
        }
        let urls = existing.sourceURLs
        let durationHours = existing.durationHours
        if existing.state.isActive {
            await revoke(sessionID: sessionID)
        }
        sessions.removeAll { $0.id == sessionID }
        runners.removeValue(forKey: sessionID)
        updateSleepAssertion()
        return try await createShare(from: urls, durationHours: durationHours)
    }

    /// Удаляет завершённую/отозванную/просроченную карточку из списка.
    @discardableResult
    func removeSession(sessionID: UUID) -> Bool {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }),
              sessions[idx].state.isTerminal else {
            return false
        }
        sessions.remove(at: idx)
        runners.removeValue(forKey: sessionID)
        updateSleepAssertion()
        return true
    }

    /// Аккуратно закрывает все исходящие сессии при выходе из приложения.
    func shutdownAll() {
        let activeRunners = Array(runners.values)
        runners.removeAll()
        for runner in activeRunners {
            Task {
                await runner.stopWithoutRevoke()
            }
        }
        sleepPreventer.release()
    }

    private func apply(_ update: SenderSessionUpdate, to id: UUID) {
        updateSession(id) { item in
            switch update {
            case .state(let newState, let errorMessage, let isConnectivityError):
                item.state = newState
                item.errorMessage = errorMessage
                item.isConnectivityError = isConnectivityError
                if case .transferring = newState {
                    item.lastProgressAt = Date()
                }
                if case .interrupted(let exp) = newState {
                    item.resumeExpiresAt = exp
                    item.speedBytesPerSec = nil
                    item.route = nil
                }
                if newState.isTerminal {
                    item.speedBytesPerSec = nil
                    if case .completed = newState {
                        item.bytesSent = item.totalSize
                    } else {
                        item.route = nil
                    }
                }
            case .progress(let bytesSent, let speed):
                if bytesSent > item.bytesSent || (speed ?? 0) > 0 {
                    item.lastProgressAt = Date()
                }
                item.bytesSent = bytesSent
                item.speedBytesPerSec = speed
            case .selection(let fileCount, let totalBytes):
                item.fileCount = fileCount
                item.totalSize = totalBytes
            case .route(let route):
                item.route = route
            }
        }
        if let item = sessions.first(where: { $0.id == id }), item.state.isTerminal {
            runners.removeValue(forKey: id)
        }
        updateSleepAssertion()
    }

    private func updateSession(_ id: UUID, _ mutate: (inout P2PShareSessionItem) -> Void) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        var item = sessions[idx]
        mutate(&item)
        if item != sessions[idx] {
            sessions[idx] = item
        }
    }

    private func updateSleepAssertion() {
        if sessions.contains(where: { $0.state.isActive }) {
            sleepPreventer.acquire()
        } else {
            sleepPreventer.release()
        }
    }
}

private enum SenderSessionUpdate: Sendable {
    case state(P2PShareSessionState, errorMessage: String?, isConnectivityError: Bool = false)
    case progress(bytesSent: UInt64, speedBytesPerSec: Double?)
    case selection(fileCount: Int, totalBytes: UInt64)
    case route(P2PTransportRoute?)
}

/// Координатор ожидания ответа `CLAIMED` от сервера сигналинга без блокировки WS-цикла.
private actor SenderClaimWaiter {
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    func awaitClaim(sendClaimAction: @escaping @Sendable () async throws -> Void) async throws {
        cancel(with: P2PShareError.cancelled)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.cancel(with: P2PShareError.signalingFailed(
                    code: "CLAIM_TIMEOUT",
                    message: L10n.t("Signaling server did not confirm CLAIM in time.")
                ))
            }
            Task { [weak self] in
                do {
                    try await sendClaimAction()
                } catch {
                    await self?.cancel(with: error)
                }
            }
        }
    }

    func resolve() {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: ())
    }

    func cancel(with error: Error) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: error)
    }
}

/// Внутренний исполнитель одной исходящей P2P-сессии (WebSocket + переподключения + WebRTC + протокол).
private actor SenderSessionRunner {
    private let id: UUID
    private let preparedShare: P2PPreparedShare
    private let link: P2PShareLink
    private var senderToken: String
    private var resumeTokenBytes: Data
    private let resumeWindowSeconds: TimeInterval?
    private let isUnlimited: Bool
    private let baseURL: URL
    private let transportFactory: P2PTransportFactory
    private let urlSession: URLSession?
    private let onUpdate: @Sendable (SenderSessionUpdate) -> Void

    private let claimWaiter = SenderClaimWaiter()

    private var lifecycleTask: Task<Void, Never>?
    private var signaling: P2PSignalingClient?
    private var activeTransport: (any P2PDataChannelTransport)?
    private var activeProtocol: P2PSenderProtocolSession?
    private var transportTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var speedWatchdogTask: Task<Void, Never>?

    private var iceServers: [String] = []
    private var isClaimed = false
    private var verifiedHashes: [UInt32: String] = [:]
    private var selectedFileIds: Set<UInt32>?
    private var didComplete = false
    private var didTerminate = false

    private var lastProgressDate: Date = .distantPast
    private var lastBytesSent: UInt64 = 0
    private var speedAnchorDate: Date?
    private var speedAnchorBytes: UInt64 = 0
    private var smoothedSpeed: Double?

    init(
        id: UUID,
        preparedShare: P2PPreparedShare,
        link: P2PShareLink,
        senderToken: String,
        resumeTokenBytes: Data,
        resumeWindowSeconds: TimeInterval?,
        isUnlimited: Bool = false,
        baseURL: URL,
        transportFactory: @escaping P2PTransportFactory,
        urlSession: URLSession?,
        onUpdate: @escaping @Sendable (SenderSessionUpdate) -> Void
    ) {
        self.id = id
        self.preparedShare = preparedShare
        self.link = link
        self.senderToken = senderToken
        self.resumeTokenBytes = resumeTokenBytes
        self.resumeWindowSeconds = resumeWindowSeconds
        self.isUnlimited = isUnlimited
        self.baseURL = baseURL
        self.transportFactory = transportFactory
        self.urlSession = urlSession
        self.onUpdate = onUpdate
    }

    func start() {
        lifecycleTask = Task { [weak self] in
            await self?.runLifecycle()
        }
    }

    func revoke() async {
        didTerminate = true
        lifecycleTask?.cancel()
        lifecycleTask = nil
        await claimWaiter.cancel(with: P2PShareError.cancelled)
        await teardownPeerTransport()
        signaling?.close()
        signaling = nil

        let token = senderToken
        let rest = P2PSignalingClient(baseURL: baseURL, urlSession: urlSession)
        try? await rest.revokeSession(sessionId: link.sessionId, senderToken: token)
        scrubSecrets()
    }

    func stopWithoutRevoke() async {
        didTerminate = true
        lifecycleTask?.cancel()
        lifecycleTask = nil
        await claimWaiter.cancel(with: P2PShareError.cancelled)
        await teardownPeerTransport()
        signaling?.close()
        signaling = nil
        scrubSecrets()
    }

    func extendResumeWindow() async -> Bool {
        guard !didComplete, !didTerminate, isClaimed else { return false }
        guard let client = signaling else { return false }
        do {
            try await client.sendTransferInterrupted()
            return true
        } catch {
            client.close()
            return false
        }
    }

    private func scrubSecrets() {
        P2PCrypto.zeroize(&resumeTokenBytes)
        senderToken = ""
    }

    private func runLifecycle() async {
        var backoffSeconds: UInt64 = 1

        while !Task.isCancelled && !didComplete && !didTerminate {
            let client = P2PSignalingClient(baseURL: baseURL, urlSession: urlSession)
            self.signaling = client

            let stream: AsyncStream<P2PSignalingEvent>
            do {
                stream = try client.connectWebSocket()
            } catch {
                if !didComplete && !didTerminate {
                    try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
                    backoffSeconds = min(10, backoffSeconds * 2)
                }
                continue
            }

            var terminalClose = false
            for await event in stream {
                if Task.isCancelled || didComplete || didTerminate { break }
                switch event {
                case .challenge(let nonce):
                    do {
                        try await client.sendAuthSender(
                            sessionId: link.sessionId,
                            senderToken: senderToken,
                            nonce: nonce
                        )
                    } catch {
                        break
                    }

                case .authOK(_, _, _, let state, _, _, let servers):
                    backoffSeconds = 1
                    self.iceServers = servers
                    if state == "claimed" || state == "transferring" || state == "interrupted" {
                        self.isClaimed = true
                    }

                case .peerJoined(let mode, let peerId):
                    let wireMode: UInt8 = mode == "resume" ? P2PWire.modeResume : P2PWire.modeInitial
                    if wireMode == P2PWire.modeInitial && isClaimed {
                        continue
                    }
                    await startPeerAttempt(mode: wireMode, peerId: peerId, client: client)

                case .peerResumed(let peerId):
                    self.isClaimed = true
                    await startPeerAttempt(mode: P2PWire.modeResume, peerId: peerId, client: client)

                case .peerConnected(let role, let peerId):
                    if role == "receiver", activeTransport == nil {
                        let wireMode: UInt8 = isClaimed ? P2PWire.modeResume : P2PWire.modeInitial
                        await startPeerAttempt(mode: wireMode, peerId: peerId ?? "", client: client)
                    }

                case .claimed:
                    self.isClaimed = true
                    await claimWaiter.resolve()

                case .answer(let sdp):
                    if let proto = activeProtocol, let transport = activeTransport {
                        do {
                            try await proto.setFingerprints(localSDP: nil, remoteSDP: sdp)
                            try transport.setRemoteDescription(sdp: sdp, type: "answer")
                        } catch {
                            await handlePeerAttemptFailed(
                                message: error.localizedDescription,
                                notifyInterrupted: isClaimed,
                                client: client
                            )
                        }
                    }

                case .iceCandidate(let candidate, let sdpMid, _):
                    try? activeTransport?.addRemoteCandidate(candidate: candidate, sdpMid: sdpMid)

                case .peerDisconnected(_, let state, let resumeExp):
                    if !didComplete {
                        await claimWaiter.cancel(with: P2PShareError.cancelled)
                        await teardownPeerTransport()
                        if isClaimed || state == "interrupted" {
                            let exp = resolvedResumeExpiry(from: resumeExp)
                            onUpdate(.state(.interrupted(resumeExpiresAt: exp), errorMessage: nil))
                        } else {
                            onUpdate(.state(.waitingForReceiver, errorMessage: nil))
                        }
                    }

                case .stateChanged(let state, let resumeExp):
                    if state == "interrupted" && !didComplete && !didTerminate {
                        let exp = resolvedResumeExpiry(from: resumeExp)
                        onUpdate(.state(.interrupted(resumeExpiresAt: exp), errorMessage: nil))
                    }

                case .bye:
                    if !didComplete {
                        await claimWaiter.cancel(with: P2PShareError.cancelled)
                        await teardownPeerTransport()
                        if isClaimed {
                            let exp = resolvedResumeExpiry(from: nil)
                            onUpdate(.state(.interrupted(resumeExpiresAt: exp), errorMessage: nil))
                        } else {
                            onUpdate(.state(.waitingForReceiver, errorMessage: nil))
                        }
                    }

                case .sessionRevoked:
                    didTerminate = true
                    terminalClose = true
                    await claimWaiter.cancel(with: P2PShareError.signalingFailed(code: "SESSION_REVOKED", message: ""))
                    await teardownPeerTransport()
                    onUpdate(.state(.revoked, errorMessage: nil))

                case .sessionExpired:
                    didTerminate = true
                    terminalClose = true
                    await claimWaiter.cancel(with: P2PShareError.signalingFailed(code: "SESSION_EXPIRED", message: ""))
                    await teardownPeerTransport()
                    onUpdate(.state(.expired, errorMessage: nil))

                case .sessionCompleted:
                    didComplete = true
                    terminalClose = true
                    await teardownPeerTransport()
                    onUpdate(.state(.completed, errorMessage: nil))

                case .error(let code, let message):
                    let err = P2PShareError.signalingFailed(code: code, message: message)
                    await claimWaiter.cancel(with: err)
                    if ["SESSION_REVOKED", "SESSION_EXPIRED", "SESSION_COMPLETED", "SESSION_NOT_FOUND", "AUTH_FAILED"].contains(code) {
                        didTerminate = true
                        terminalClose = true
                        await teardownPeerTransport()
                        if code == "SESSION_EXPIRED" {
                            onUpdate(.state(.expired, errorMessage: nil))
                        } else if code == "SESSION_REVOKED" {
                            onUpdate(.state(.revoked, errorMessage: nil))
                        } else if code == "SESSION_COMPLETED" {
                            didComplete = true
                            onUpdate(.state(.completed, errorMessage: nil))
                        } else {
                            onUpdate(.state(.failed(err.localizedDescription), errorMessage: err.localizedDescription))
                        }
                    }

                case .closed(let code, _):
                    await claimWaiter.cancel(with: P2PShareError.signalingFailed(
                        code: "WS_CLOSED",
                        message: L10n.t("Connection to the signaling server was closed.")
                    ))
                    if code == 4000 || code == 4001 {
                        terminalClose = true
                        if !didComplete && !didTerminate {
                            didTerminate = true
                            let closedMessage = L10n.t("Session closed by server.")
                            onUpdate(.state(.failed(closedMessage), errorMessage: closedMessage))
                        }
                    }

                case .offer:
                    break
                }
            }

            client.close()
            self.signaling = nil

            if terminalClose || didComplete || didTerminate || Task.isCancelled {
                break
            }

            try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
            backoffSeconds = min(10, backoffSeconds * 2)
        }

        await teardownPeerTransport()
        scrubSecrets()
    }

    private func startPeerAttempt(mode: UInt8, peerId: String, client: P2PSignalingClient) async {
        await teardownPeerTransport()
        onUpdate(.state(.handshaking, errorMessage: nil))

        let transport: any P2PDataChannelTransport
        do {
            transport = try transportFactory(iceServers)
        } catch {
            didTerminate = true
            onUpdate(.state(.failed(error.localizedDescription), errorMessage: error.localizedDescription))
            return
        }
        self.activeTransport = transport

        let claimWaiter = self.claimWaiter
        let hooks = P2PSenderHooks(
            onClaimRequired: { resumeAuthKeyHex in
                try await claimWaiter.awaitClaim {
                    try await client.sendClaim(resumeAuthKeyHex: resumeAuthKeyHex, peerId: peerId)
                }
            },
            onAuthRejected: {
                try? await client.sendAuthRejected()
            },
            onTransferStarted: { [weak self] in
                try? await client.sendTransferStarted()
                await self?.markTransferring()
            },
            onProgress: { [weak self] bytesSent, totalBytes in
                Task { [weak self] in
                    await self?.handleProgress(bytesSent: bytesSent, totalBytes: totalBytes)
                }
            },
            onSelectionChanged: { [weak self] fileCount, totalBytes in
                Task { [weak self] in
                    await self?.handleSelectionChanged(fileCount: fileCount, totalBytes: totalBytes)
                }
            },
            onTransferComplete: { [weak self] _ in
                try await client.sendComplete()
                await self?.markCompleted()
            }
        )

        let proto = P2PSenderProtocolSession(
            preparedShare: preparedShare,
            sessionIdBytes: link.sessionIdBytes,
            secretBytes: link.secretBytes,
            resumeTokenBytes: resumeTokenBytes,
            mode: mode,
            transport: transport,
            hooks: hooks,
            previouslyVerifiedHashes: verifiedHashes,
            previouslySelectedFileIds: selectedFileIds
        )
        self.activeProtocol = proto

        if mode == P2PWire.modeResume {
            onUpdate(.state(.transferring, errorMessage: nil))
        }

        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(P2PShareConstants.connectTimeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.handleConnectTimeout(client: client)
        }

        transportTask = Task { [weak self] in
            await self?.consumeTransportEvents(transport: transport, proto: proto, client: client)
        }

        do {
            try transport.startOffer(channelLabel: P2PWire.dataChannelLabel)
        } catch {
            await handlePeerAttemptFailed(
                message: error.localizedDescription,
                notifyInterrupted: isClaimed,
                client: client
            )
        }
    }

    private func consumeTransportEvents(
        transport: any P2PDataChannelTransport,
        proto: P2PSenderProtocolSession,
        client: P2PSignalingClient
    ) async {
        for await event in transport.events {
            if didComplete || didTerminate || Task.isCancelled { break }
            do {
                switch event {
                case .localDescription(let sdp, let type):
                    try await proto.setFingerprints(localSDP: sdp, remoteSDP: nil)
                    if type.lowercased() == "offer" {
                        try await client.sendOffer(sdp: sdp)
                    }

                case .localCandidate(let candidate, let sdpMid):
                    try? await client.sendIceCandidate(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: 0)

                case .dataChannelOpen:
                    connectTimeoutTask?.cancel()
                    connectTimeoutTask = nil
                    if let route = transport.selectedRoute {
                        onUpdate(.route(route))
                    }
                    try await proto.handleTransportOpen()

                case .dataChannelMessage(let data):
                    try await proto.handleIncomingMessage(data)

                case .bufferedAmountLow:
                    await proto.handleBufferedAmountLow()

                case .dataChannelClosed:
                    await proto.handleClosed()
                    self.verifiedHashes = await proto.currentVerifiedHashes()
                    self.selectedFileIds = await proto.currentSelectedFileIds()
                    if let streamErr = await proto.lastStreamingError(),
                       case P2PShareError.fileModifiedTOCTOU = streamErr {
                        didTerminate = true
                        onUpdate(.state(.failed(streamErr.localizedDescription), errorMessage: streamErr.localizedDescription))
                        await teardownPeerTransport()
                        return
                    }
                    if !didComplete && !didTerminate {
                        await handlePeerAttemptFailed(
                            message: nil,
                            notifyInterrupted: isClaimed,
                            client: client
                        )
                    }
                    return

                case .iceStateChanged(let state):
                    if state == .connected || state == .completed,
                       let route = transport.selectedRoute {
                        onUpdate(.route(route))
                    }
                    if state == .failed && !didComplete && !didTerminate {
                        await handlePeerAttemptFailed(
                            message: P2PShareConstants.natFailureMessage,
                            notifyInterrupted: isClaimed,
                            client: client,
                            isConnectivityError: true
                        )
                        return
                    }

                case .connectionStateChanged(let state):
                    if state == .failed && !didComplete && !didTerminate {
                        await handlePeerAttemptFailed(
                            message: P2PShareConstants.natFailureMessage,
                            notifyInterrupted: isClaimed,
                            client: client,
                            isConnectivityError: true
                        )
                        return
                    }

                case .error(let msg):
                    if !didComplete && !didTerminate {
                        await handlePeerAttemptFailed(
                            message: msg,
                            notifyInterrupted: isClaimed,
                            client: client
                        )
                        return
                    }
                }
            } catch let toctou as P2PShareError where {
                if case .fileModifiedTOCTOU = toctou { return true }
                return false
            }() {
                didTerminate = true
                onUpdate(.state(.failed(toctou.localizedDescription), errorMessage: toctou.localizedDescription))
                await teardownPeerTransport()
                return
            } catch {
                if !didComplete && !didTerminate {
                    await handlePeerAttemptFailed(
                        message: error.localizedDescription,
                        notifyInterrupted: isClaimed,
                        client: client
                    )
                }
                return
            }
        }
    }

    private func handleConnectTimeout(client: P2PSignalingClient) async {
        guard !didComplete, !didTerminate else { return }
        if activeTransport?.isOpen != true {
            await handlePeerAttemptFailed(
                message: P2PShareConstants.natFailureMessage,
                notifyInterrupted: isClaimed,
                client: client,
                isConnectivityError: true
            )
        }
    }

    private func handlePeerAttemptFailed(
        message: String?,
        notifyInterrupted: Bool,
        client: P2PSignalingClient,
        isConnectivityError: Bool = false
    ) async {
        await claimWaiter.cancel(with: P2PShareError.cancelled)
        await teardownPeerTransport()
        if notifyInterrupted {
            try? await client.sendTransferInterrupted()
            let exp = resolvedResumeExpiry(from: nil)
            onUpdate(.state(.interrupted(resumeExpiresAt: exp), errorMessage: message, isConnectivityError: isConnectivityError))
        } else {
            onUpdate(.state(.waitingForReceiver, errorMessage: message, isConnectivityError: isConnectivityError))
        }
    }

    private func resolvedResumeExpiry(from serverDate: Date?) -> Date? {
        if let serverDate {
            return serverDate
        }
        if isUnlimited {
            return nil
        }
        return resumeWindowSeconds.map { Date().addingTimeInterval($0) }
    }

    private func markTransferring() {
        isClaimed = true
        speedAnchorDate = nil
        smoothedSpeed = nil
        lastProgressDate = Date()
        startSpeedWatchdog()
        onUpdate(.state(.transferring, errorMessage: nil))
    }

    private func markCompleted() {
        didComplete = true
        speedWatchdogTask?.cancel()
        speedWatchdogTask = nil
        onUpdate(.state(.completed, errorMessage: nil))
    }

    private func startSpeedWatchdog() {
        speedWatchdogTask?.cancel()
        speedWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { break }
                await self?.checkSpeedStall()
            }
        }
    }

    private func checkSpeedStall() {
        guard !didComplete, !didTerminate else { return }
        if Date().timeIntervalSince(lastProgressDate) >= 3.0, smoothedSpeed != nil {
            smoothedSpeed = nil
            onUpdate(.progress(bytesSent: max(speedAnchorBytes, lastBytesSent), speedBytesPerSec: nil))
        }
    }

    private func handleSelectionChanged(fileCount: Int, totalBytes: UInt64) {
        onUpdate(.selection(fileCount: fileCount, totalBytes: totalBytes))
    }

    private func handleProgress(bytesSent: UInt64, totalBytes: UInt64) {
        let now = Date()
        lastBytesSent = max(lastBytesSent, bytesSent)
        if bytesSent < totalBytes && now.timeIntervalSince(lastProgressDate) < 0.1 {
            return
        }
        lastProgressDate = now

        if let anchorDate = speedAnchorDate {
            let dt = now.timeIntervalSince(anchorDate)
            if dt >= 0.25 && bytesSent >= speedAnchorBytes {
                let instant = Double(bytesSent - speedAnchorBytes) / dt
                smoothedSpeed = smoothedSpeed.map { $0 * 0.7 + instant * 0.3 } ?? instant
                speedAnchorDate = now
                speedAnchorBytes = bytesSent
            }
        } else {
            speedAnchorDate = now
            speedAnchorBytes = bytesSent
        }

        onUpdate(.progress(bytesSent: bytesSent, speedBytesPerSec: smoothedSpeed))
    }

    private func teardownPeerTransport() async {
        speedWatchdogTask?.cancel()
        speedWatchdogTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        if let proto = activeProtocol {
            await proto.handleClosed()
            self.verifiedHashes = await proto.currentVerifiedHashes()
            self.selectedFileIds = await proto.currentSelectedFileIds()
        }
        transportTask?.cancel()
        transportTask = nil
        activeTransport?.close()
        activeTransport = nil
        activeProtocol = nil
    }
}
