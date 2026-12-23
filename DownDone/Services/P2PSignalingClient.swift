import Foundation

/// Строгая политика ICE-серверов: ТОЛЬКО STUN (`stun:...`).
/// Любые `turn:` / `turns:` и серверы с учётными данными отбрасываются.
enum P2PIceServerPolicy {
    static func isValidStunURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("stun:") else { return false }
        let rest = String(trimmed.dropFirst(5))
        guard !rest.isEmpty else { return false }

        // Разбираем host и опциональный :port (поддержка IPv6 в скобках)
        let hostPart: String
        let portPart: String?
        if rest.hasPrefix("[") {
            guard let closeIdx = rest.firstIndex(of: "]") else { return false }
            hostPart = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
            let after = rest[rest.index(after: closeIdx)...]
            if after.isEmpty {
                portPart = nil
            } else if after.hasPrefix(":") {
                portPart = String(after.dropFirst())
            } else {
                return false
            }
            guard !hostPart.isEmpty,
                  hostPart.allSatisfy({ $0.isHexDigit || $0 == ":" }) else {
                return false
            }
        } else {
            let parts = rest.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 1 {
                hostPart = String(parts[0])
                portPart = nil
            } else if parts.count == 2 {
                hostPart = String(parts[0])
                portPart = String(parts[1])
            } else {
                return false
            }
            guard !hostPart.isEmpty,
                  hostPart.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
                return false
            }
        }

        if let portPart {
            guard !portPart.isEmpty,
                  portPart.count <= 5,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portPart),
                  (1...65535).contains(port) else {
                return false
            }
        }
        return true
    }

    /// Фильтрует список ICE-URL, оставляя только валидные `stun:` адреса.
    static func filterStunOnly(_ rawURLs: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in rawURLs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidStunURL(trimmed) else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Извлекает только STUN-адреса из JSON-массива `iceServers` сервера сигналинга.
    static func parseIceServersFromJSON(_ rawList: Any?) -> [String] {
        guard let list = rawList as? [Any] else { return [] }
        var candidates: [String] = []
        for entry in list {
            if let str = entry as? String {
                candidates.append(str)
            } else if let dict = entry as? [String: Any] {
                // Строго запрещаем серверы с username/credential (TURN-политика)
                if dict["username"] != nil || dict["credential"] != nil {
                    continue
                }
                if let urlStr = dict["urls"] as? String {
                    candidates.append(urlStr)
                } else if let urlArr = dict["urls"] as? [String] {
                    candidates.append(contentsOf: urlArr)
                }
            }
        }
        return filterStunOnly(candidates)
    }
}

struct P2PSignalingSessionCreated: Sendable, Equatable {
    let sessionId: String
    let senderToken: String
    let idleExpiresAt: Date?
    let resumeWindowSeconds: Int?
    let isUnlimited: Bool
}

enum P2PSignalingEvent: Sendable {
    case challenge(nonce: String)
    case authOK(
        role: String,
        mode: String?,
        sessionId: String,
        state: String,
        peerId: String?,
        senderOnline: Bool?,
        iceServers: [String]
    )
    case peerJoined(mode: String, peerId: String)
    case peerResumed(peerId: String)
    case peerConnected(role: String, peerId: String?)
    case peerDisconnected(role: String, state: String, resumeExpiresAt: Date?)
    case stateChanged(state: String, resumeExpiresAt: Date?)
    case claimed(state: String)
    case offer(sdp: String)
    case answer(sdp: String)
    case iceCandidate(candidate: String, sdpMid: String?, sdpMLineIndex: Int?)
    case bye(reason: String?)
    case sessionRevoked(reason: String?)
    case sessionExpired(reason: String?)
    case sessionCompleted
    case error(code: String, message: String)
    case closed(code: Int, reason: String?)
}

/// Клиент сигналинга Stage 11B (REST + WebSocket `/ws/v1/signal`).
/// Не логирует токены, ключи, SDP, ICE-кандидатов и идентификаторы сессий.
final class P2PSignalingClient: @unchecked Sendable {
    let baseURL: URL
    private let session: URLSession
    private let lock = NSLock()
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var eventContinuation: AsyncStream<P2PSignalingEvent>.Continuation?
    private var isClosed = false

    static func defaultBaseURL() -> URL {
        #if DEBUG
        if let env = ProcessInfo.processInfo.environment["DOWNDONE_SHARE_BASE_URL"],
           let url = URL(string: env.trimmingCharacters(in: .whitespacesAndNewlines)),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           url.host != nil {
            return url
        }
        #endif
        return P2PShareConstants.defaultBaseURL
    }

    init(baseURL: URL = P2PSignalingClient.defaultBaseURL(), urlSession: URLSession? = nil) {
        self.baseURL = baseURL
        if let urlSession {
            self.session = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60 * 60 * 24 * 365
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            self.session = URLSession(configuration: config)
        }
    }

    deinit {
        close()
    }

    // MARK: - REST API

    func createSession(secretBytes: Data, durationHours: Int? = nil) async throws -> P2PSignalingSessionCreated {
        let url = baseURL.appendingPathComponent("api/v1/sessions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var key = try P2PCrypto.deriveInitialReceiverKey(secretBytes: secretBytes)
        defer { P2PCrypto.zeroize(&key) }
        var body: [String: Any] = [
            "initialReceiverKey": P2PCrypto.bytesToHex(key)
        ]
        if let durationHours {
            body["durationHours"] = max(1, min(P2PShareConstants.maxShareDurationHours, durationHours))
        } else {
            body["durationHours"] = NSNull()
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw P2PShareError.signalingFailed(
                code: "NETWORK_ERROR",
                message: L10n.t("Invalid response from signaling server.")
            )
        }
        guard http.statusCode == 201 else {
            let errCode = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw P2PShareError.signalingFailed(
                code: errCode ?? "HTTP_\(http.statusCode)",
                message: L10n.f("Signaling server returned status %lld.", http.statusCode)
            )
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionId = obj["sessionId"] as? String,
              let senderToken = obj["senderToken"] as? String else {
            throw P2PShareError.signalingFailed(
                code: "INVALID_RESPONSE",
                message: L10n.t("Invalid session creation JSON.")
            )
        }
        guard obj["initialReceiverAuth"] as? Bool == true else {
            try? await revokeSession(sessionId: sessionId, senderToken: senderToken)
            throw P2PShareError.signalingFailed(
                code: "INITIAL_RECEIVER_AUTH_UNSUPPORTED",
                message: L10n.t("Invalid response from signaling server.")
            )
        }
        let idleExpiresAt = (obj["idleExpiresAt"] as? String).flatMap(Self.parseISO8601)
        let isUnlimited = (obj["unlimited"] as? Bool) == true
        let resumeWindowSeconds: Int? = isUnlimited
            ? nil
            : (obj["resumeWindowSeconds"] as? Int ?? Int(P2PShareConstants.defaultResumeWindowSeconds))

        return P2PSignalingSessionCreated(
            sessionId: sessionId,
            senderToken: senderToken,
            idleExpiresAt: idleExpiresAt,
            resumeWindowSeconds: resumeWindowSeconds,
            isUnlimited: isUnlimited
        )
    }

    func revokeSession(sessionId: String, senderToken: String) async throws {
        let url = baseURL.appendingPathComponent("api/v1/sessions").appendingPathComponent(sessionId)
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(senderToken)", forHTTPHeaderField: "Authorization")

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw P2PShareError.signalingFailed(
                code: "NETWORK_ERROR",
                message: L10n.t("Invalid response when revoking link.")
            )
        }
        guard http.statusCode == 200 || http.statusCode == 401 else {
            throw P2PShareError.signalingFailed(
                code: "HTTP_\(http.statusCode)",
                message: L10n.f("Failed to revoke link (HTTP %lld).", http.statusCode)
            )
        }
    }

    // MARK: - WebSocket `/ws/v1/signal`

    func connectWebSocket() throws -> AsyncStream<P2PSignalingEvent> {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw P2PShareError.signalingFailed(
                code: "INVALID_URL",
                message: L10n.t("Invalid signaling base URL.")
            )
        }
        let isHTTPS = comps.scheme?.lowercased() == "https"
        comps.scheme = isHTTPS ? "wss" : "ws"
        comps.path = "/ws/v1/signal"
        comps.query = nil
        comps.fragment = nil
        guard let wsURL = comps.url else {
            throw P2PShareError.signalingFailed(
                code: "INVALID_URL",
                message: L10n.t("Failed to build WebSocket URL.")
            )
        }

        close()

        var continuationRef: AsyncStream<P2PSignalingEvent>.Continuation?
        let stream = AsyncStream<P2PSignalingEvent> { continuation in
            continuationRef = continuation
        }
        let continuation = continuationRef!

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 20
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16_384

        lock.lock()
        self.isClosed = false
        self.wsTask = task
        self.eventContinuation = continuation
        lock.unlock()

        task.resume()

        let reader: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.readLoop(task: task, continuation: continuation)
        }
        let pinger: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.pingLoop(task: task)
        }
        lock.lock()
        self.receiveTask = reader
        self.pingTask = pinger
        lock.unlock()

        return stream
    }

    func sendJSON(_ dictionary: [String: Any]) async throws {
        let (task, closed): (URLSessionWebSocketTask?, Bool) = lock.withLock {
            (self.wsTask, self.isClosed)
        }

        guard !closed, let task else {
            throw P2PShareError.signalingFailed(
                code: "WS_CLOSED",
                message: L10n.t("Signaling channel is closed.")
            )
        }
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [])
        guard let text = String(data: data, encoding: .utf8) else {
            throw P2PShareError.protocolError(L10n.t("Failed to encode signaling JSON."))
        }
        try await task.send(.string(text))
    }

    func sendAuthSender(sessionId: String, senderToken: String, nonce: String) async throws {
        let proof = try P2PCrypto.computeSignalingSenderProof(senderToken: senderToken, nonce: nonce)
        try await sendJSON([
            "type": "AUTH_SENDER",
            "sessionId": sessionId,
            "proof": proof
        ])
    }

    func sendAuthReceiverInitial(sessionId: String, secretBytes: Data, nonce: String) async throws {
        let proof = try P2PCrypto.computeSignalingInitialProof(secretBytes: secretBytes, nonce: nonce)
        try await sendJSON([
            "type": "AUTH_RECEIVER",
            "sessionId": sessionId,
            "mode": "initial",
            "proof": proof
        ])
    }

    func sendAuthReceiverResume(sessionId: String, resumeTokenBytes: Data, nonce: String) async throws {
        let proof = try P2PCrypto.computeSignalingResumeProof(resumeTokenBytes: resumeTokenBytes, nonce: nonce)
        try await sendJSON([
            "type": "AUTH_RECEIVER",
            "sessionId": sessionId,
            "mode": "resume",
            "proof": proof
        ])
    }

    func sendClaim(resumeAuthKeyHex: String, peerId: String) async throws {
        try await sendJSON([
            "type": "CLAIM",
            "resumeAuthKey": resumeAuthKeyHex,
            "peerId": peerId
        ])
    }

    func sendTransferStarted() async throws {
        try await sendJSON(["type": "TRANSFER_STARTED"])
    }

    func sendTransferInterrupted() async throws {
        try await sendJSON(["type": "TRANSFER_INTERRUPTED"])
    }

    func sendComplete() async throws {
        try await sendJSON(["type": "COMPLETE"])
    }

    func sendAuthRejected() async throws {
        try await sendJSON(["type": "AUTH_REJECTED"])
    }

    func sendOffer(sdp: String) async throws {
        try await sendJSON(["type": "OFFER", "sdp": sdp])
    }

    func sendAnswer(sdp: String) async throws {
        try await sendJSON(["type": "ANSWER", "sdp": sdp])
    }

    func sendIceCandidate(candidate: String, sdpMid: String?, sdpMLineIndex: Int? = nil) async throws {
        var payload: [String: Any] = [
            "type": "ICE_CANDIDATE",
            "candidate": candidate
        ]
        payload["sdpMid"] = sdpMid ?? NSNull()
        payload["sdpMLineIndex"] = sdpMLineIndex ?? NSNull()
        try await sendJSON(payload)
    }

    func sendBye(reason: String? = nil) async throws {
        var payload: [String: Any] = ["type": "BYE"]
        if let reason {
            payload["reason"] = String(reason.prefix(128))
        }
        try await sendJSON(payload)
    }

    func close() {
        lock.lock()
        isClosed = true
        let task = wsTask
        let reader = receiveTask
        let pinger = pingTask
        let cont = eventContinuation
        wsTask = nil
        receiveTask = nil
        pingTask = nil
        eventContinuation = nil
        lock.unlock()

        pinger?.cancel()
        reader?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        cont?.finish()
    }

    private func pingLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if Task.isCancelled { break }
            let stillActive: Bool = lock.withLock {
                !self.isClosed && self.wsTask === task
            }
            guard stillActive else { break }
            let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                task.sendPing { error in
                    cont.resume(returning: error == nil)
                }
            }
            if !ok {
                task.cancel(with: .goingAway, reason: nil)
                break
            }
        }
    }

    private func readLoop(
        task: URLSessionWebSocketTask,
        continuation: AsyncStream<P2PSignalingEvent>.Continuation
    ) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text):
                    if let event = Self.parseEvent(from: text) {
                        continuation.yield(event)
                    }
                case .data:
                    // Сервер Stage 11B использует только текстовые JSON-кадры
                    break
                @unknown default:
                    break
                }
            } catch {
                let closeCode = task.closeCode.rawValue
                let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                continuation.yield(.closed(code: closeCode, reason: closeReason))
                continuation.finish()
                return
            }
        }
        continuation.finish()
    }

    static func parseEvent(from text: String) -> P2PSignalingEvent? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "CHALLENGE":
            guard let nonce = obj["nonce"] as? String else { return nil }
            return .challenge(nonce: nonce)

        case "AUTH_OK":
            let role = obj["role"] as? String ?? ""
            let mode = obj["mode"] as? String
            let sessionId = obj["sessionId"] as? String ?? ""
            let state = obj["state"] as? String ?? ""
            let peerId = obj["peerId"] as? String
            let senderOnline = obj["senderOnline"] as? Bool
            let iceServers = P2PIceServerPolicy.parseIceServersFromJSON(obj["iceServers"])
            return .authOK(
                role: role,
                mode: mode,
                sessionId: sessionId,
                state: state,
                peerId: peerId,
                senderOnline: senderOnline,
                iceServers: iceServers
            )

        case "PEER_JOINED":
            let mode = obj["mode"] as? String ?? "initial"
            let peerId = obj["peerId"] as? String ?? ""
            return .peerJoined(mode: mode, peerId: peerId)

        case "PEER_RESUMED":
            let peerId = obj["peerId"] as? String ?? ""
            return .peerResumed(peerId: peerId)

        case "PEER_CONNECTED":
            let role = obj["role"] as? String ?? ""
            let peerId = obj["peerId"] as? String
            return .peerConnected(role: role, peerId: peerId)

        case "PEER_DISCONNECTED":
            let role = obj["role"] as? String ?? ""
            let state = obj["state"] as? String ?? ""
            let resumeExp = (obj["resumeExpiresAt"] as? String).flatMap(parseISO8601)
            return .peerDisconnected(role: role, state: state, resumeExpiresAt: resumeExp)

        case "STATE_CHANGED":
            let state = obj["state"] as? String ?? ""
            let resumeExp = (obj["resumeExpiresAt"] as? String).flatMap(parseISO8601)
            return .stateChanged(state: state, resumeExpiresAt: resumeExp)

        case "CLAIMED":
            let state = obj["state"] as? String ?? "claimed"
            return .claimed(state: state)

        case "OFFER":
            guard let sdp = obj["sdp"] as? String else { return nil }
            return .offer(sdp: sdp)

        case "ANSWER":
            guard let sdp = obj["sdp"] as? String else { return nil }
            return .answer(sdp: sdp)

        case "ICE_CANDIDATE":
            let candidate = obj["candidate"] as? String ?? ""
            let sdpMid = obj["sdpMid"] as? String
            let sdpMLineIndex = obj["sdpMLineIndex"] as? Int
            return .iceCandidate(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)

        case "BYE":
            return .bye(reason: obj["reason"] as? String)

        case "SESSION_REVOKED":
            return .sessionRevoked(reason: obj["reason"] as? String)

        case "SESSION_EXPIRED":
            return .sessionExpired(reason: obj["reason"] as? String)

        case "SESSION_COMPLETED":
            return .sessionCompleted

        case "ERROR":
            let code = obj["code"] as? String ?? "SIGNAL_ERROR"
            let message = obj["message"] as? String ?? ""
            return .error(code: code, message: message)

        default:
            return nil
        }
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: str) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: str)
    }
}
