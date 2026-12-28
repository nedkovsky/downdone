import Foundation

#if DOWNDONE_WEBRTC_LINKED
import CLibDataChannel
import os

/// Потокобезопасная таблица слабых ссылок `[Int32: WeakBox]` для C-коллбэков libdatachannel.
/// Полностью исключает `Unmanaged.passUnretained(self)` и риск UAF после закрытия сессии.
private final class P2PRtcHandleTable: @unchecked Sendable {
    private final class WeakBox {
        weak var transport: P2PLibDataChannelTransport?
        init(_ transport: P2PLibDataChannelTransport) {
            self.transport = transport
        }
    }

    static let shared = P2PRtcHandleTable()

    private let lock = NSLock()
    private var entries: [Int32: WeakBox] = [:]

    func register(handle: Int32, transport: P2PLibDataChannelTransport) {
        lock.lock()
        entries[handle] = WeakBox(transport)
        lock.unlock()
    }

    func unregister(handle: Int32) {
        lock.lock()
        entries.removeValue(forKey: handle)
        lock.unlock()
    }

    func lookup(handle: Int32) -> P2PLibDataChannelTransport? {
        lock.lock()
        let transport = entries[handle]?.transport
        lock.unlock()
        return transport
    }
}

/// Однократная инициализация логгера libdatachannel с перенаправлением в os.Logger (никогда в stdout).
private enum P2PRtcGlobalLogger {
    static let osLogger = Logger(subsystem: "com.denbych.DownDone", category: "P2PWebRTC")

    static let initializeOnce: Void = {
        rtcInitLogger(RTC_LOG_WARNING) { level, messagePtr in
            guard let messagePtr else { return }
            let msg = String(cString: messagePtr)
            // Никогда не логируем SDP/кандидаты/токены: только уровень ошибки без сырых данных
            switch level {
            case RTC_LOG_FATAL, RTC_LOG_ERROR:
                P2PRtcGlobalLogger.osLogger.error("libdatachannel error (len=\(msg.count, privacy: .public))")
            case RTC_LOG_WARNING:
                P2PRtcGlobalLogger.osLogger.warning("libdatachannel warning (len=\(msg.count, privacy: .public))")
            default:
                break
            }
        }
    }()
}

/// Производственная обёртка над `libdatachannel` (v0.24.8, C API `rtc/rtc.h`).
/// Строго STUN-only, потокобезопасная таблица хендлов, защита от дублирующегося DataChannel,
/// проверка `rtcIsOpen`, backpressure и безопасный teardown.
final class P2PLibDataChannelTransport: SpaceCursorTransport, @unchecked Sendable {
    static let configuredMaxMessageSize: Int32 = 262_144

    private let lock = NSLock()
    private let continuation: AsyncStream<P2PTransportEvent>.Continuation
    let events: AsyncStream<P2PTransportEvent>

    private var pc: Int32 = -1
    private var dc: Int32 = -1
    // Serialize native cursor operations with teardown. C callbacks only take
    // the state lock, since callbacks may run synchronously during setup.
    private let cursorOperations = NSLock()
    private var cursorDC: Int32 = -1
    private var cursorInitiator: Bool?
    private var cursorEnded = false
    private let cursorPipe = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
    var cursorMessages: AsyncStream<Data> { cursorPipe.stream }
    private var _isClosed = false
    private var _isDeleted = false
    private var didFireOpen = false
    private var _localSDP: String?
    private var _remoteSDP: String?
    private var pendingRemoteCandidates: [(candidate: String, mid: String)] = []
    private var portMappingTask: Task<Void, Never>?
    private var portLeases: [RouterPortMappingLease] = []

    var isOpen: Bool {
        lock.lock()
        let dcId = dc
        let closed = _isClosed
        lock.unlock()
        guard !closed, dcId >= 0 else { return false }
        return rtcIsOpen(dcId)
    }

    var bufferedAmount: Int {
        lock.lock()
        let dcId = dc
        let closed = _isClosed
        lock.unlock()
        guard !closed, dcId >= 0 else { return 0 }
        let amount = rtcGetBufferedAmount(dcId)
        return amount > 0 ? Int(amount) : 0
    }

    var negotiatedMaxMessageSize: Int {
        lock.lock()
        let dcId = dc
        let closed = _isClosed
        lock.unlock()
        guard !closed, dcId >= 0 else { return Int(Self.configuredMaxMessageSize) }
        let negotiated = Int(rtcMaxMessageSize(dcId))
        return negotiated > 0 ? negotiated : Int(Self.configuredMaxMessageSize)
    }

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

    var selectedRoute: P2PTransportRoute? {
        lock.lock()
        let pcId = pc
        let closed = _isClosed
        lock.unlock()
        guard !closed, pcId >= 0 else { return nil }

        var localBuf = [CChar](repeating: 0, count: 512)
        var remoteBuf = [CChar](repeating: 0, count: 512)
        let rc = rtcGetSelectedCandidatePair(
            pcId,
            &localBuf,
            Int32(localBuf.count),
            &remoteBuf,
            Int32(remoteBuf.count)
        )
        guard rc >= 0 else { return nil }

        let localCand = String(
            decoding: localBuf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)),
            as: UTF8.self
        )
        let remoteCand = String(
            decoding: remoteBuf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)),
            as: UTF8.self
        )
        return P2PTransportRoute.classify(localCandidate: localCand, remoteCandidate: remoteCand)
    }

    private let expectedLabel: String

    init(iceServers: [String], connectivity: P2PConnectivitySettings = .load(),
         expectedLabel: String = P2PWire.dataChannelLabel) throws {
        self.expectedLabel = expectedLabel
        _ = P2PRtcGlobalLogger.initializeOnce

        var cont: AsyncStream<P2PTransportEvent>.Continuation!
        self.events = AsyncStream<P2PTransportEvent> { cont = $0 }
        self.continuation = cont

        // Строгая STUN-only фильтрация перед передачей в libdatachannel
        let safeStun = connectivity.effectiveIceServers(from: iceServers)
        let mappedPort: UInt16? = connectivity.enablePortMapping ? TorrentPortAllocator.allocateUDP() : nil
        let cStrings: [UnsafeMutablePointer<CChar>?] = safeStun.map { strdup($0) }
        defer {
            for ptr in cStrings {
                if let ptr { free(ptr) }
            }
        }
        var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }

        let pcId: Int32 = constPtrs.withUnsafeMutableBufferPointer { buf in
            var config = rtcConfiguration()
            config.iceServers = buf.isEmpty ? nil : buf.baseAddress
            config.iceServersCount = Int32(buf.count)
            config.iceTransportPolicy = RTC_TRANSPORT_POLICY_ALL
            config.certificateType = RTC_CERTIFICATE_ECDSA
            config.enableIceTcp = connectivity.enableIceTcp
            config.enableIceUdpMux = connectivity.enableIceUdpMux
            if let mappedPort {
                config.portRangeBegin = mappedPort
                config.portRangeEnd = mappedPort
            }
            config.maxMessageSize = Self.configuredMaxMessageSize
            return rtcCreatePeerConnection(&config)
        }

        guard pcId >= 0 else {
            cont.finish()
            throw P2PShareError.protocolError(
                L10n.f("Failed to create PeerConnection (code %lld)", Int64(pcId))
            )
        }

        self.pc = pcId
        P2PRtcHandleTable.shared.register(handle: pcId, transport: self)

        if let mappedPort {
            let mapTCP = connectivity.enableIceTcp
            self.portMappingTask = Task.detached(priority: .utility) { [weak self] in
                var acquired: [RouterPortMappingLease] = []
                if let udpLease = await RouterPortMapper.map(port: mappedPort, protocolKind: .udp) {
                    acquired.append(udpLease)
                }
                if mapTCP, let tcpLease = await RouterPortMapper.map(port: mappedPort, protocolKind: .tcp) {
                    acquired.append(tcpLease)
                }
                guard !acquired.isEmpty else { return }
                let shouldReleaseImmediately: Bool
                if let self {
                    shouldReleaseImmediately = self.lock.withLock {
                        if self._isClosed || self._isDeleted {
                            return true
                        }
                        self.portLeases.append(contentsOf: acquired)
                        return false
                    }
                } else {
                    shouldReleaseImmediately = true
                }
                if shouldReleaseImmediately {
                    for lease in acquired {
                        await lease.release()
                    }
                }
            }
        }

        _ = rtcSetLocalDescriptionCallback(pcId) { pcHandle, sdpPtr, typePtr, _ in
            guard let sdpPtr, let typePtr,
                  let transport = P2PRtcHandleTable.shared.lookup(handle: pcHandle) else {
                return
            }
            let sdp = String(cString: sdpPtr)
            let type = String(cString: typePtr)
            transport.handleLocalDescription(sdp: sdp, type: type)
        }

        _ = rtcSetLocalCandidateCallback(pcId) { pcHandle, candPtr, midPtr, _ in
            guard let candPtr,
                  let transport = P2PRtcHandleTable.shared.lookup(handle: pcHandle) else {
                return
            }
            let rawCand = String(cString: candPtr)
            let mid = midPtr.map { String(cString: $0) }
            // Убираем ведущий "a=" для совместимости с Chrome RTCPeerConnection.addIceCandidate
            let cleaned = rawCand.hasPrefix("a=") ? String(rawCand.dropFirst(2)) : rawCand
            transport.handleLocalCandidate(candidate: cleaned, sdpMid: mid)
        }

        _ = rtcSetStateChangeCallback(pcId) { pcHandle, state, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: pcHandle) else { return }
            transport.handleConnectionStateChange(state)
        }

        _ = rtcSetIceStateChangeCallback(pcId) { pcHandle, iceState, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: pcHandle) else { return }
            transport.handleIceStateChange(iceState)
        }

        _ = rtcSetDataChannelCallback(pcId) { pcHandle, dcHandle, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: pcHandle) else {
                _ = rtcClose(dcHandle)
                _ = rtcDeleteDataChannel(dcHandle)
                return
            }
            transport.handleIncomingDataChannel(dcHandle)
        }
    }

    deinit {
        destroyResources()
    }

    // MARK: - P2PDataChannelTransport

    func startOffer(channelLabel: String) throws {
        lock.lock()
        let pcId = pc
        let closed = _isClosed
        lock.unlock()

        guard !closed, pcId >= 0 else {
            throw P2PShareError.cancelled
        }

        let dcId = channelLabel.withCString { cLabel in
            rtcCreateDataChannel(pcId, cLabel)
        }
        guard dcId >= 0 else {
            throw P2PShareError.protocolError(
                L10n.f("Failed to create DataChannel (code %lld)", Int64(dcId))
            )
        }
        attachDataChannel(dcId)
    }

    func setRemoteDescription(sdp: String, type: String) throws {
        lock.lock()
        let pcId = pc
        let closed = _isClosed
        lock.unlock()

        guard !closed, pcId >= 0 else {
            throw P2PShareError.cancelled
        }

        let rc = sdp.withCString { cSdp in
            type.withCString { cType in
                rtcSetRemoteDescription(pcId, cSdp, cType)
            }
        }
        guard rc == 0 else {
            throw P2PShareError.protocolError(
                L10n.f("rtcSetRemoteDescription returned error %lld", Int64(rc))
            )
        }

        lock.lock()
        _remoteSDP = sdp
        let queued = pendingRemoteCandidates
        pendingRemoteCandidates.removeAll()
        lock.unlock()

        for item in queued {
            applyRemoteCandidate(pcId: pcId, candidate: item.candidate, mid: item.mid)
        }
    }

    func addRemoteCandidate(candidate: String, sdpMid: String?) throws {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed.hasPrefix("a=") ? String(trimmed.dropFirst(2)) : trimmed
        let mid = sdpMid ?? "0"

        lock.lock()
        let pcId = pc
        let closed = _isClosed
        if !closed && _remoteSDP == nil {
            pendingRemoteCandidates.append((normalized, mid))
            lock.unlock()
            return
        }
        lock.unlock()

        guard !closed, pcId >= 0 else { return }
        applyRemoteCandidate(pcId: pcId, candidate: normalized, mid: mid)
    }

    func send(_ data: Data) throws {
        lock.lock()
        let dcId = dc
        let closed = _isClosed
        lock.unlock()

        guard !closed else { throw P2PShareError.cancelled }
        guard dcId >= 0, rtcIsOpen(dcId) else {
            throw P2PShareError.protocolError(L10n.t("DataChannel is not open"))
        }

        let rc: Int32 = data.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: CChar.self).baseAddress
            return rtcSendMessage(dcId, ptr, Int32(data.count))
        }
        guard rc >= 0 else {
            throw P2PShareError.protocolError(
                L10n.f("DataChannel send error (code %lld)", Int64(rc))
            )
        }
    }

    func setBufferedAmountLowThreshold(_ bytes: Int) {
        lock.lock()
        let dcId = dc
        let closed = _isClosed
        lock.unlock()
        guard !closed, dcId >= 0 else { return }
        _ = rtcSetBufferedAmountLowThreshold(dcId, Int32(max(0, bytes)))
    }

    func waitForDrain(timeoutSeconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !isOpen || bufferedAmount <= 0 {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
    }

    func close() {
        destroyResources()
    }

    // MARK: - Ephemeral space cursor channel

    func enableCursorChannel(initiator: Bool) throws {
        cursorOperations.lock()
        defer { cursorOperations.unlock() }
        let handle = try lock.withLock { () throws -> Int32 in
            guard expectedLabel == P2PDefaultTransport.spaceLabel, !_isClosed, !cursorEnded,
                  pc >= 0, dc >= 0, didFireOpen else { throw P2PShareError.transportUnavailable }
            if let cursorInitiator {
                guard cursorInitiator == initiator else { throw P2PShareError.transportUnavailable }
                return -1
            }
            cursorInitiator = initiator
            return pc
        }
        guard initiator, handle >= 0 else { return }
        var options = rtcDataChannelInit()
        options.reliability.unordered = true
        options.reliability.unreliable = true
        options.reliability.maxRetransmits = 0
        let id = P2PDefaultTransport.cursorLabel.withCString { rtcCreateDataChannelEx(handle, $0, &options) }
        guard id >= 0, attachCursor(id, initiatedLocally: true) else {
            lock.withLock { cursorEnded = true }
            cursorPipe.continuation.finish()
            throw P2PShareError.transportUnavailable
        }
    }

    private var activeCursor: Int32 {
        lock.withLock { _isClosed || cursorEnded ? -1 : cursorDC }
    }

    var cursorOpen: Bool {
        cursorOperations.withLock {
            let id = activeCursor
            return id >= 0 && rtcIsOpen(id)
        }
    }

    func sendCursor(_ data: Data) -> Bool {
        guard (1...1024).contains(data.count) else { return false }
        return cursorOperations.withLock {
            let id = activeCursor
            guard id >= 0, rtcIsOpen(id), (0..<8192).contains(rtcGetBufferedAmount(id)),
                  rtcMaxMessageSize(id) >= Int32(data.count) else { return false }
            return data.withUnsafeBytes {
                rtcSendMessage(id, $0.bindMemory(to: CChar.self).baseAddress, Int32(data.count)) >= 0
            }
        }
    }

    private func finishCursor(_ id: Int32) {
        let finish = lock.withLock {
            guard cursorDC == id, !cursorEnded else { return false }
            cursorEnded = true
            return true
        }
        if finish { cursorPipe.continuation.finish() }
    }

    /// Called with cursorOperations held. Keep an accepted handle until
    /// teardown, including after a remote close, so it cannot be replaced.
    private func attachCursor(_ id: Int32, initiatedLocally: Bool) -> Bool {
        var options = rtcReliability()
        guard rtcGetDataChannelReliability(id, &options) >= 0,
              options.unordered, options.unreliable,
              options.maxPacketLifeTime == 0, options.maxRetransmits == 0,
              lock.withLock({
                  guard !_isClosed, !cursorEnded, cursorDC < 0,
                        cursorInitiator == initiatedLocally else { return false }
                  cursorDC = id
                  return true
              }) else {
            _ = rtcClose(id)
            _ = rtcDeleteDataChannel(id)
            return false
        }
        P2PRtcHandleTable.shared.register(handle: id, transport: self)
        let closed = rtcSetClosedCallback(id) { handle, _ in
            P2PRtcHandleTable.shared.lookup(handle: handle)?.finishCursor(handle)
        }
        let error = rtcSetErrorCallback(id) { handle, _, _ in
            P2PRtcHandleTable.shared.lookup(handle: handle)?.finishCursor(handle)
        }
        let message = rtcSetMessageCallback(id) { handle, bytes, size, _ in
            guard size > 0, size <= 1024, let bytes,
                  let transport = P2PRtcHandleTable.shared.lookup(handle: handle),
                  transport.activeCursor == handle else { return }
            transport.cursorPipe.continuation.yield(Data(bytes: bytes, count: Int(size)))
        }
        guard closed >= 0, error >= 0, message >= 0, !rtcIsClosed(id) else {
            finishCursor(id)
            _ = rtcClose(id)
            return false
        }
        return true
    }

    // MARK: - Internal Callbacks

    private func applyRemoteCandidate(pcId: Int32, candidate: String, mid: String) {
        _ = candidate.withCString { cCand in
            mid.withCString { cMid in
                rtcAddRemoteCandidate(pcId, cCand, cMid)
            }
        }
    }

    private func handleLocalDescription(sdp: String, type: String) {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return
        }
        _localSDP = sdp
        lock.unlock()
        continuation.yield(.localDescription(sdp: sdp, type: type))
    }

    private func handleLocalCandidate(candidate: String, sdpMid: String?) {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        continuation.yield(.localCandidate(candidate: candidate, sdpMid: sdpMid))
    }

    private func handleConnectionStateChange(_ state: rtcState) {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        if let mapped = P2PConnectionState(rawValue: Int(state.rawValue)) {
            continuation.yield(.connectionStateChanged(mapped))
        }
    }

    private func handleIceStateChange(_ state: rtcIceState) {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        if let mapped = P2PIceState(rawValue: Int(state.rawValue)) {
            continuation.yield(.iceStateChanged(mapped))
        }
    }

    private func handleIncomingDataChannel(_ dcId: Int32) {
        // Проверяем метку канала и запрещаем дублирующие DataChannel
        var labelBuf = [CChar](repeating: 0, count: 128)
        let labelLen = rtcGetDataChannelLabel(dcId, &labelBuf, Int32(labelBuf.count))
        let label = labelLen > 0
            ? String(decoding: labelBuf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
            : ""

        if label == P2PDefaultTransport.cursorLabel {
            cursorOperations.withLock { _ = attachCursor(dcId, initiatedLocally: false) }
            return
        }

        lock.lock()
        let reject = _isClosed || dc >= 0 || label != expectedLabel
        lock.unlock()

        if reject {
            _ = rtcClose(dcId)
            _ = rtcDeleteDataChannel(dcId)
            return
        }
        attachDataChannel(dcId)
    }

    private func attachDataChannel(_ dcId: Int32) {
        lock.lock()
        if _isClosed || self.dc >= 0 {
            lock.unlock()
            _ = rtcClose(dcId)
            _ = rtcDeleteDataChannel(dcId)
            return
        }
        self.dc = dcId
        lock.unlock()

        P2PRtcHandleTable.shared.register(handle: dcId, transport: self)
        let closedAfterRegister: Bool = lock.withLock { _isClosed }
        if closedAfterRegister {
            P2PRtcHandleTable.shared.unregister(handle: dcId)
            _ = rtcClose(dcId)
            _ = rtcDeleteDataChannel(dcId)
            return
        }
        _ = rtcSetBufferedAmountLowThreshold(dcId, Int32(P2PShareConstants.bufferedLowThreshold))

        _ = rtcSetOpenCallback(dcId) { dcHandle, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: dcHandle) else { return }
            transport.fireOpenOnce()
        }

        _ = rtcSetClosedCallback(dcId) { dcHandle, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: dcHandle) else { return }
            transport.handleDataChannelClosed()
        }

        _ = rtcSetErrorCallback(dcId) { dcHandle, errPtr, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: dcHandle) else { return }
            let message = errPtr.map { String(cString: $0) } ?? "DataChannel error"
            transport.handleDataChannelError(message)
        }

        _ = rtcSetBufferedAmountLowCallback(dcId) { dcHandle, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: dcHandle) else { return }
            transport.handleBufferedAmountLow()
        }

        _ = rtcSetMessageCallback(dcId) { dcHandle, msgPtr, size, _ in
            guard let transport = P2PRtcHandleTable.shared.lookup(handle: dcHandle) else { return }
            // В libdatachannel size >= 0 означает бинарный фрейм; size < 0 — текстовый (отклоняем).
            guard size >= 0 else {
                transport.handleDataChannelError(L10n.t("Received non-binary message on DataChannel"))
                return
            }
            let data: Data
            if size == 0 || msgPtr == nil {
                data = Data()
            } else {
                data = Data(bytes: msgPtr!, count: Int(size))
            }
            transport.handleDataChannelMessage(data)
        }

        // Обязательная проверка: входящий DataChannel может уже быть открыт к моменту установки callback
        if rtcIsOpen(dcId) {
            fireOpenOnce()
        }
    }

    private func fireOpenOnce() {
        lock.lock()
        if didFireOpen || _isClosed {
            lock.unlock()
            return
        }
        didFireOpen = true
        let dcId = dc
        lock.unlock()

        let negotiated = dcId >= 0 ? Int(rtcMaxMessageSize(dcId)) : Int(Self.configuredMaxMessageSize)
        let maxMsg = negotiated > 0 ? negotiated : Int(Self.configuredMaxMessageSize)
        continuation.yield(.dataChannelOpen(maxMessageSize: maxMsg))
    }

    private func handleDataChannelMessage(_ data: Data) {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        continuation.yield(.dataChannelMessage(data))
    }

    private func handleDataChannelClosed() {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        continuation.yield(.dataChannelClosed)
    }

    private func handleDataChannelError(_ message: String) {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        continuation.yield(.error(message))
    }

    private func handleBufferedAmountLow() {
        lock.lock()
        let closed = _isClosed
        lock.unlock()
        guard !closed else { return }
        continuation.yield(.bufferedAmountLow)
    }

    private func destroyResources() {
        cursorOperations.lock()
        lock.lock()
        if _isDeleted {
            lock.unlock()
            cursorOperations.unlock()
            return
        }
        _isClosed = true
        _isDeleted = true
        let dcId = dc
        let cursorId = cursorDC
        cursorDC = -1
        let pcId = pc
        let mappingTask = portMappingTask
        let leasesToRelease = portLeases
        dc = -1
        pc = -1
        portMappingTask = nil
        portLeases.removeAll()
        pendingRemoteCandidates.removeAll()
        lock.unlock()
        cursorOperations.unlock()

        cursorPipe.continuation.finish()
        if cursorId >= 0 {
            P2PRtcHandleTable.shared.unregister(handle: cursorId)
            _ = rtcClose(cursorId)
            _ = rtcDeleteDataChannel(cursorId)
        }

        mappingTask?.cancel()
        if !leasesToRelease.isEmpty {
            Task.detached(priority: .utility) {
                for lease in leasesToRelease {
                    await lease.release()
                }
            }
        }

        // Сначала убираем хендлы из таблицы, чтобы поздние C-коллбэки не могли вызвать transport
        if dcId >= 0 {
            P2PRtcHandleTable.shared.unregister(handle: dcId)
        }
        if pcId >= 0 {
            P2PRtcHandleTable.shared.unregister(handle: pcId)
        }

        continuation.finish()

        if dcId >= 0 {
            _ = rtcClose(dcId)
            _ = rtcDeleteDataChannel(dcId)
        }
        if pcId >= 0 {
            _ = rtcClosePeerConnection(pcId)
            _ = rtcDeletePeerConnection(pcId)
        }
    }
}
#endif
