import Foundation

enum P2PIceState: Int, Sendable, Equatable {
    case new = 0
    case checking = 1
    case connected = 2
    case completed = 3
    case failed = 4
    case disconnected = 5
    case closed = 6
}

enum P2PConnectionState: Int, Sendable, Equatable {
    case new = 0
    case connecting = 1
    case connected = 2
    case disconnected = 3
    case failed = 4
    case closed = 5
}

/// Фактический маршрут выбранной пары ICE-кандидатов WebRTC.
enum P2PTransportRoute: String, Sendable, Equatable {
    case lan
    case directInternet

    var title: String {
        switch self {
        case .lan: L10n.t("LAN")
        case .directInternet: L10n.t("Direct P2P")
        }
    }

    var systemImage: String {
        switch self {
        case .lan: "wifi"
        case .directInternet: "globe"
        }
    }

    /// Определяет маршрут по строке выбранной пары ICE-кандидатов (`rtcGetSelectedCandidatePair`).
    /// Не логирует сырые адреса; возвращает `nil`, если пара ещё не выбрана или формат не распознан.
    static func classify(localCandidate: String, remoteCandidate: String) -> P2PTransportRoute? {
        guard let local = parseCandidate(localCandidate),
              let remote = parseCandidate(remoteCandidate) else {
            return nil
        }
        if local.type == "relay" || remote.type == "relay" {
            return .directInternet
        }
        if local.type == "host" && remote.type == "host" {
            return .lan
        }
        let localPrivate = isLocalOrPrivateAddress(local.address)
        let remotePrivate = isLocalOrPrivateAddress(remote.address)
        if localPrivate && remotePrivate {
            return .lan
        }
        return .directInternet
    }

    private struct ParsedCandidate {
        let address: String
        let type: String
    }

    private static func parseCandidate(_ raw: String) -> ParsedCandidate? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasPrefix("a=") ? String(trimmed.dropFirst(2)) : trimmed
        let tokens = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        // RFC 5245: candidate:<foundation> <component> <protocol> <priority> <address> <port> typ <type> ...
        guard tokens.count >= 8,
              tokens[0].lowercased().hasPrefix("candidate:") else {
            return nil
        }
        guard let typIndex = tokens.firstIndex(where: { $0.lowercased() == "typ" }),
              typIndex + 1 < tokens.count else {
            return nil
        }
        return ParsedCandidate(
            address: tokens[4],
            type: tokens[typIndex + 1].lowercased()
        )
    }

    private static func isLocalOrPrivateAddress(_ address: String) -> Bool {
        let lower = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if lower.hasSuffix(".local") || lower == "localhost" {
            return true
        }
        return HTTPURLPolicy.isForbiddenIPAddress(lower)
    }
}

enum P2PTransportEvent: Sendable {
    case localDescription(sdp: String, type: String)
    case localCandidate(candidate: String, sdpMid: String?)
    case dataChannelOpen(maxMessageSize: Int)
    case dataChannelMessage(Data)
    case dataChannelClosed
    case bufferedAmountLow
    case iceStateChanged(P2PIceState)
    case connectionStateChanged(P2PConnectionState)
    case error(String)
}

/// Абстракция WebRTC DataChannel транспорта (реальный libdatachannel или InMemory для автономных проверок).
protocol P2PDataChannelTransport: AnyObject, Sendable {
    var events: AsyncStream<P2PTransportEvent> { get }
    var isOpen: Bool { get }
    var bufferedAmount: Int { get }
    var negotiatedMaxMessageSize: Int { get }
    var localSDP: String? { get }
    var remoteSDP: String? { get }
    var selectedRoute: P2PTransportRoute? { get }

    func startOffer(channelLabel: String) throws
    func setRemoteDescription(sdp: String, type: String) throws
    func addRemoteCandidate(candidate: String, sdpMid: String?) throws
    func send(_ data: Data) throws
    func setBufferedAmountLowThreshold(_ bytes: Int)
    func waitForDrain(timeoutSeconds: TimeInterval) async
    func close()
}

/// Optional, lossy side channel on an existing space connection. Only the guest
/// initiates it, after catalog negotiation. Failure never closes the catalog.
protocol SpaceCursorTransport: P2PDataChannelTransport {
    func enableCursorChannel(initiator: Bool) throws
    var cursorMessages: AsyncStream<Data> { get }
    func sendCursor(_ data: Data) -> Bool
    var cursorOpen: Bool { get }
}

extension P2PDataChannelTransport {
    var selectedRoute: P2PTransportRoute? { nil }

    /// Вычисляет безопасный размер полезной нагрузки CHUNK с учётом 46-байтного оверхеда
    /// (CHUNK 17B + AEAD header 13B + GCM tag 16B < 64B запаса), чтобы итоговый
    /// зашифрованный фрейм НИКОГДА не превышал `negotiatedMaxMessageSize` (включая 16 KiB SCTP-пиры).
    var effectiveChunkSize: Int {
        Self.effectiveChunkSize(forNegotiatedMaxMessageSize: negotiatedMaxMessageSize)
    }

    static func effectiveChunkSize(forNegotiatedMaxMessageSize negotiated: Int) -> Int {
        guard negotiated > 0 else { return P2PShareConstants.defaultChunkSize }
        if negotiated > 1088 {
            return max(1024, min(P2PShareConstants.defaultChunkSize, negotiated - 64))
        }
        return max(256, negotiated - 64)
    }
}

/// Фабрика транспортов (в обычной сборке с DOWNDONE_WEBRTC_LINKED создаёт P2PLibDataChannelTransport).
typealias P2PTransportFactory = @Sendable (_ iceServers: [String]) throws -> any P2PDataChannelTransport

enum P2PDefaultTransport {
    static var isWebRTCLinked: Bool {
        #if DOWNDONE_WEBRTC_LINKED
        true
        #else
        false
        #endif
    }

    static let spaceLabel = "downdone-space-v1"
    static let cursorLabel = "downdone-space-cursor-v1"

    static func makeSpaceTransport(iceServers: [String]) throws -> any P2PDataChannelTransport {
        #if DOWNDONE_WEBRTC_LINKED
        return try P2PLibDataChannelTransport(iceServers: iceServers, expectedLabel: spaceLabel)
        #else
        throw P2PShareError.transportUnavailable
        #endif
    }

    static func makeTransport(iceServers: [String]) throws -> any P2PDataChannelTransport {
        #if DOWNDONE_WEBRTC_LINKED
        let connectivity = P2PConnectivitySettings.load()
        return try P2PLibDataChannelTransport(
            iceServers: connectivity.effectiveIceServers(from: iceServers),
            connectivity: connectivity
        )
        #else
        throw P2PShareError.transportUnavailable
        #endif
    }
}

/// Детерминированный парный in-memory транспорт для автономных unit/integration тестов (verify-11c)
/// без линковки libdatachannel.a. Имитирует SDP с реальными SHA-256 DTLS-отпечатками,
/// доставку сообщений в FIFO-порядке, backpressure и обрыв соединения.
final class InMemoryP2PTransport: P2PDataChannelTransport, @unchecked Sendable {
    private let lock = NSLock()
    private weak var peer: InMemoryP2PTransport?
    private let continuation: AsyncStream<P2PTransportEvent>.Continuation
    let events: AsyncStream<P2PTransportEvent>

    private var _isOpen = false
    private var _isClosed = false
    private var _localSDP: String?
    private var _remoteSDP: String?
    private let maxMsgSize: Int
    private let syntheticFingerprint: String
    private var outgoingInterceptor: (@Sendable (Data) -> Data?)?
    private var _selectedRoute: P2PTransportRoute?

    var selectedRoute: P2PTransportRoute? {
        lock.lock()
        defer { lock.unlock() }
        return _selectedRoute
    }

    func setSelectedRoute(_ route: P2PTransportRoute?) {
        lock.lock()
        _selectedRoute = route
        lock.unlock()
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isOpen && !_isClosed
    }

    var bufferedAmount: Int { 0 }

    var negotiatedMaxMessageSize: Int { maxMsgSize }

    var localSDP: String? {
        lock.lock()
        defer { lock.unlock() }
        return _localSDP
    }

    var remoteSDP: String? {
        lock.lock()
        defer { lock.unlock() }
        return _remoteSDP
    }

    init(fingerprintHexBytes: Data, maxMessageSize: Int = 262_144) {
        var cont: AsyncStream<P2PTransportEvent>.Continuation!
        self.events = AsyncStream<P2PTransportEvent> { cont = $0 }
        self.continuation = cont
        self.maxMsgSize = maxMessageSize
        let fp = fingerprintHexBytes.map { String(format: "%02x", $0) }.joined(separator: ":")
        self.syntheticFingerprint = "sha-256 \(fp)"
    }

    static func makePair(maxMessageSize: Int = 262_144) -> (sender: InMemoryP2PTransport, receiver: InMemoryP2PTransport) {
        let a = InMemoryP2PTransport(fingerprintHexBytes: P2PCrypto.randomBytes(count: 32), maxMessageSize: maxMessageSize)
        let b = InMemoryP2PTransport(fingerprintHexBytes: P2PCrypto.randomBytes(count: 32), maxMessageSize: maxMessageSize)
        a.peer = b
        b.peer = a
        return (a, b)
    }

    func setOutgoingInterceptor(_ interceptor: (@Sendable (Data) -> Data?)?) {
        lock.lock()
        outgoingInterceptor = interceptor
        lock.unlock()
    }

    private func makeSyntheticSDP(role: String) -> String {
        """
        v=0\r
        o=- 123456 2 IN IP4 127.0.0.1\r
        s=-\r
        t=0 0\r
        a=fingerprint:\(syntheticFingerprint)\r
        a=setup:\(role)\r
        m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
        a=mid:0\r
        a=max-message-size:\(maxMsgSize)\r
        """
    }

    func startOffer(channelLabel: String) throws {
        let sdp = makeSyntheticSDP(role: "actpass")
        lock.lock()
        _localSDP = sdp
        lock.unlock()
        continuation.yield(.localDescription(sdp: sdp, type: "offer"))
    }

    func setRemoteDescription(sdp: String, type: String) throws {
        _ = try P2PCrypto.extractDtlsFingerprint(sdp: sdp)
        lock.lock()
        _remoteSDP = sdp
        let isOffer = type.lowercased() == "offer"
        var answerSDP: String?
        if isOffer {
            let ans = makeSyntheticSDP(role: "active")
            _localSDP = ans
            answerSDP = ans
        }
        let remotePeer = peer
        lock.unlock()

        if let answerSDP {
            continuation.yield(.localDescription(sdp: answerSDP, type: "answer"))
        } else if let remotePeer {
            // Answer получен offerer'ом — открываем оба конца канала
            markOpen()
            remotePeer.markOpen()
        }
    }

    func addRemoteCandidate(candidate: String, sdpMid: String?) throws {
        // No-op в памяти
    }

    func send(_ data: Data) throws {
        lock.lock()
        let open = _isOpen && !_isClosed
        let target = peer
        let interceptor = outgoingInterceptor
        lock.unlock()

        guard open else {
            throw P2PShareError.protocolError(L10n.t("Data channel is closed"))
        }
        let payload: Data
        if let interceptor {
            guard let modified = interceptor(data) else { return }
            payload = modified
        } else {
            payload = data
        }
        target?.deliverIncoming(payload)
    }

    func setBufferedAmountLowThreshold(_ bytes: Int) {}

    func waitForDrain(timeoutSeconds: TimeInterval) async {}

    func close() {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return
        }
        _isClosed = true
        _isOpen = false
        let target = peer
        peer = nil
        lock.unlock()

        continuation.yield(.dataChannelClosed)
        continuation.finish()
        target?.peerDidClose()
    }

    private func markOpen() {
        lock.lock()
        if _isOpen || _isClosed {
            lock.unlock()
            return
        }
        _isOpen = true
        let maxMsg = maxMsgSize
        lock.unlock()

        continuation.yield(.iceStateChanged(.connected))
        continuation.yield(.connectionStateChanged(.connected))
        continuation.yield(.dataChannelOpen(maxMessageSize: maxMsg))
    }

    private func deliverIncoming(_ data: Data) {
        lock.lock()
        let active = _isOpen && !_isClosed
        lock.unlock()
        guard active else { return }
        continuation.yield(.dataChannelMessage(data))
    }

    private func peerDidClose() {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return
        }
        _isOpen = false
        lock.unlock()
        continuation.yield(.dataChannelClosed)
    }
}
