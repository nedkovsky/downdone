import CryptoKit
import Darwin
import Foundation

/// S3.2k Final Acceptance & Load Benchmark harness over real loopback WebRTC (libdatachannel).
///
/// Subcommands:
///   BenchSpaceDrag <port> contention
///   BenchSpaceDrag <port> geometry
///   BenchSpaceDrag <port> load <100|1000|10000>
///   BenchSpaceDrag <port> file-load 10000
///
/// All timestamps use the shared hardware monotonic clock (`DispatchTime.now().uptimeNanoseconds`)
/// within one process (zero IPC skew). Optimized builds never strip invariant checks.
@main
struct BenchSpaceDrag {
    // MARK: - Error & Invariant Guard

    struct BenchFailure: Error, CustomStringConvertible {
        let line: Int
        let reason: String
        var description: String { "FAIL (line \(line)): \(reason)" }
    }

    private static func require(
        _ condition: Bool,
        _ reason: @autoclosure () -> String = "invariant violated",
        line: Int = #line
    ) throws {
        if !condition {
            throw BenchFailure(line: line, reason: reason())
        }
    }

    private static func nowNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func msBetween(_ startNs: UInt64, _ endNs: UInt64) -> Double {
        endNs >= startNs ? Double(endNs - startNs) / 1_000_000.0 : 0.0
    }

    private static func round(_ value: Double, decimals: Int = 3) -> Double {
        let factor = pow(10.0, Double(decimals))
        return (value * factor).rounded() / factor
    }

    private static func emitJSON(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        fflush(stdout)
    }

    private static func peakRSSMiB() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        return round(Double(ru.ru_maxrss) / (1024.0 * 1024.0), decimals: 2)
    }

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func writeRandomFile(at url: URL, byteCount: Int) throws -> String {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = byteCount
        var block = [UInt8](repeating: 0, count: 1_048_576)
        while remaining > 0 {
            let chunkLen = min(remaining, block.count)
            block.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                arc4random_buf(base, chunkLen)
            }
            let data = Data(bytes: block, count: chunkLen)
            hasher.update(data: data)
            try handle.write(contentsOf: data)
            remaining -= chunkLen
        }
        try handle.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Latency Statistics

    struct LatencyStats {
        let count: Int
        let p50Ms: Double
        let p95Ms: Double
        let maxMs: Double

        static func from(_ samples: [Double], label: String) throws -> LatencyStats {
            try require(!samples.isEmpty, "Zero delivered samples for \(label)")
            let sorted = samples.sorted()
            let n = sorted.count
            return LatencyStats(
                count: n,
                p50Ms: round(sorted[(n - 1) / 2]),
                p95Ms: round(sorted[max(0, (n * 95 - 1) / 100)]),
                maxMs: round(sorted[n - 1])
            )
        }
    }

    // MARK: - Metered Space WebRTC Transport

    struct SpaceCounters: Sendable {
        var bytesIn = 0
        var bytesOut = 0
        var syncRequests = 0
        var snapshotPages = 0
        var catalogChanges = 0
        var zoneDeltasTotal = 0
        var zoneDeltasByZone: [String: Int] = [:]
        var maxCatalogBufferedBytes = 0
        var cursorSent = 0
        var cursorBytesOut = 0
        var cursorReceived = 0
        var cursorBytesIn = 0
        var previewSent = 0
        var previewBytesOut = 0
        var previewReceived = 0
        var previewBytesIn = 0
        var cursorSendRejected = 0
        var injectedPreviewDrops = 0
        var injectedPreviewReorders = 0
        var outOfOrderPreviewReceived = 0
        var sawDragSubscribe = false
        var sawZoneDragSubscribe = false
    }

    final class MeteredSpaceTransport: P2PDataChannelTransport, SpaceCursorTransport, @unchecked Sendable {
        let events: AsyncStream<P2PTransportEvent>
        let cursorMessages: AsyncStream<Data>

        private let base: any SpaceCursorTransport
        private let eventCont: AsyncStream<P2PTransportEvent>.Continuation
        private let cursorCont: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var eventPump: Task<Void, Never>?
        private var cursorPump: Task<Void, Never>?
        private var counters = SpaceCounters()
        private var maxPreviewSeqByToken: [String: UInt64] = [:]

        // Controlled fault injection (Stage 1 contention only).
        private var dropNextOutgoingPreviews = 0
        private var reorderNextTwoOutgoing = false
        private var heldOutgoingPreview: Data?

        private var zoneResultHandler: (@Sendable (String, String, UInt64) -> Void)?

        init(base: any SpaceCursorTransport) {
            self.base = base
            var eCont: AsyncStream<P2PTransportEvent>.Continuation!
            var cCont: AsyncStream<Data>.Continuation!
            self.events = AsyncStream { eCont = $0 }
            self.cursorMessages = AsyncStream(bufferingPolicy: .bufferingNewest(32)) { cCont = $0 }
            self.eventCont = eCont
            self.cursorCont = cCont

            self.eventPump = Task { [weak self] in
                for await ev in base.events {
                    guard let self else { break }
                    self.recordBuffered()
                    if case .dataChannelMessage(let data) = ev {
                        self.recordIncomingCatalog(data)
                    }
                    self.eventCont.yield(ev)
                }
                self?.eventCont.finish()
            }
        }

        func setZoneResultHandler(_ handler: (@Sendable (String, String, UInt64) -> Void)?) {
            lock.withLock { zoneResultHandler = handler }
        }

        func armDropNextOutgoingPreviews(_ count: Int) {
            lock.withLock { dropNextOutgoingPreviews = count }
        }

        func armReorderNextTwoOutgoingPreviews() {
            lock.withLock {
                reorderNextTwoOutgoing = true
                heldOutgoingPreview = nil
            }
        }

        private func recordBuffered() {
            let amt = base.bufferedAmount
            if amt > 0 {
                lock.withLock {
                    if amt > counters.maxCatalogBufferedBytes {
                        counters.maxCatalogBufferedBytes = amt
                    }
                }
            }
        }

        private func recordIncomingCatalog(_ data: Data) {
            let ts = nowNs()
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = obj?["type"] as? String
            var ackCallback: (@Sendable (String, String, UInt64) -> Void)?
            var ackOpId: String?
            var ackStatus: String?

            lock.withLock {
                counters.bytesIn += data.count
                if type == "SPACE_CATALOG_SNAPSHOT" {
                    counters.snapshotPages += 1
                } else if type == "SPACE_CATALOG_CHANGED" {
                    counters.catalogChanges += 1
                    if let delta = obj?["zone_delta"] as? [String: Any] {
                        counters.zoneDeltasTotal += 1
                        if let zoneId = delta["zone_id"] as? String {
                            counters.zoneDeltasByZone[zoneId, default: 0] += 1
                        }
                    }
                } else if type == "SPACE_ZONE_RESULT",
                          let opId = obj?["id"] as? String,
                          let status = obj?["status"] as? String {
                    ackCallback = zoneResultHandler
                    ackOpId = opId
                    ackStatus = status
                }
            }
            if let cb = ackCallback, let opId = ackOpId, let status = ackStatus {
                cb(opId, status, ts)
            }
        }

        private func recordOutgoingCatalog(_ data: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = obj?["type"] as? String
            lock.withLock {
                counters.bytesOut += data.count
                if type == "SPACE_SYNC_REQUEST" {
                    counters.syncRequests += 1
                } else if type == "SPACE_DRAG_SUBSCRIBE" {
                    counters.sawDragSubscribe = true
                    if let v = obj?["zone_drag_version"] as? NSNumber,
                       CFGetTypeID(v) != CFBooleanGetTypeID(),
                       v.intValue == 1 {
                        counters.sawZoneDragSubscribe = true
                    }
                }
            }
        }

        func snapshot() -> SpaceCounters {
            recordBuffered()
            return lock.withLock { counters }
        }

        func zoneDeltas(for zoneId: String, since prev: SpaceCounters) -> Int {
            let now = snapshot()
            return now.zoneDeltasByZone[zoneId, default: 0] - prev.zoneDeltasByZone[zoneId, default: 0]
        }

        func resetMaxBuffered() {
            lock.withLock { counters.maxCatalogBufferedBytes = 0 }
        }

        // P2PDataChannelTransport
        var isOpen: Bool { base.isOpen }
        var bufferedAmount: Int { base.bufferedAmount }
        var negotiatedMaxMessageSize: Int { base.negotiatedMaxMessageSize }
        var localSDP: String? { base.localSDP }
        var remoteSDP: String? { base.remoteSDP }
        var selectedRoute: P2PTransportRoute? { base.selectedRoute }
        func startOffer(channelLabel: String) throws { try base.startOffer(channelLabel: channelLabel) }
        func setRemoteDescription(sdp: String, type: String) throws { try base.setRemoteDescription(sdp: sdp, type: type) }
        func addRemoteCandidate(candidate: String, sdpMid: String?) throws { try base.addRemoteCandidate(candidate: candidate, sdpMid: sdpMid) }
        func setBufferedAmountLowThreshold(_ bytes: Int) { base.setBufferedAmountLowThreshold(bytes) }
        func waitForDrain(timeoutSeconds: TimeInterval) async { await base.waitForDrain(timeoutSeconds: timeoutSeconds) }

        func send(_ data: Data) throws {
            recordOutgoingCatalog(data)
            try base.send(data)
            recordBuffered()
        }

        // SpaceCursorTransport
        var cursorOpen: Bool { base.cursorOpen }

        func enableCursorChannel(initiator: Bool) throws {
            try base.enableCursorChannel(initiator: initiator)
            let needStart = lock.withLock {
                if cursorPump != nil { return false }
                return true
            }
            guard needStart else { return }
            let task = Task { [weak self] in
                guard let self else { return }
                for await data in self.base.cursorMessages {
                    self.recordIncomingCursor(data)
                    self.cursorCont.yield(data)
                }
                self.cursorCont.finish()
            }
            lock.withLock { cursorPump = task }
        }

        private func recordIncomingCursor(_ data: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = obj?["type"] as? String
            lock.withLock {
                if type == "SPACE_DRAG_PREVIEW" {
                    counters.previewReceived += 1
                    counters.previewBytesIn += data.count
                    if let tok = obj?["token"] as? String,
                       let seqStr = obj?["seq"] as? String,
                       let seq = UInt64(seqStr) {
                        let prev = maxPreviewSeqByToken[tok] ?? 0
                        if seq <= prev {
                            counters.outOfOrderPreviewReceived += 1
                        } else {
                            maxPreviewSeqByToken[tok] = seq
                        }
                    }
                } else {
                    counters.cursorReceived += 1
                    counters.cursorBytesIn += data.count
                }
            }
        }

        func sendCursor(_ data: Data) -> Bool {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let isPreview = obj?["type"] as? String == "SPACE_DRAG_PREVIEW"

            if isPreview {
                enum Action { case sendNow, dropInjected, holdFirst, sendReordered(held: Data) }
                let action: Action = lock.withLock {
                    if dropNextOutgoingPreviews > 0 {
                        dropNextOutgoingPreviews -= 1
                        counters.injectedPreviewDrops += 1
                        return .dropInjected
                    }
                    if reorderNextTwoOutgoing {
                        if let held = heldOutgoingPreview {
                            heldOutgoingPreview = nil
                            reorderNextTwoOutgoing = false
                            counters.injectedPreviewReorders += 1
                            return .sendReordered(held: held)
                        } else {
                            heldOutgoingPreview = data
                            return .holdFirst
                        }
                    }
                    return .sendNow
                }

                switch action {
                case .dropInjected:
                    // Pretend local send succeeded so guest advances seq; packet is dropped after local send.
                    lock.withLock {
                        counters.previewSent += 1
                        counters.previewBytesOut += data.count
                    }
                    return true
                case .holdFirst:
                    lock.withLock {
                        counters.previewSent += 1
                        counters.previewBytesOut += data.count
                    }
                    return true
                case .sendReordered(let held):
                    let ok1 = base.sendCursor(data)
                    let ok2 = base.sendCursor(held)
                    lock.withLock {
                        if ok1 {
                            counters.previewSent += 1
                            counters.previewBytesOut += data.count
                        } else {
                            counters.cursorSendRejected += 1
                        }
                        if !ok2 {
                            counters.cursorSendRejected += 1
                        }
                    }
                    return ok1
                case .sendNow:
                    let ok = base.sendCursor(data)
                    lock.withLock {
                        if ok {
                            counters.previewSent += 1
                            counters.previewBytesOut += data.count
                        } else {
                            counters.cursorSendRejected += 1
                        }
                    }
                    return ok
                }
            }

            let ok = base.sendCursor(data)
            lock.withLock {
                if ok {
                    counters.cursorSent += 1
                    counters.cursorBytesOut += data.count
                } else {
                    counters.cursorSendRejected += 1
                }
            }
            return ok
        }

        func close() {
            eventPump?.cancel()
            cursorPump?.cancel()
            eventCont.finish()
            cursorCont.finish()
            base.close()
        }
    }

    // MARK: - Metered P2P File Transfer Transport (separate PeerConnection, strictly STUN-only)

    final class MeteredP2PTransport: P2PDataChannelTransport, @unchecked Sendable {
        let events: AsyncStream<P2PTransportEvent>
        private let base: any P2PDataChannelTransport
        private let cont: AsyncStream<P2PTransportEvent>.Continuation
        private let lock = NSLock()
        private var pump: Task<Void, Never>?
        private let meter: TransferMeter

        init(base: any P2PDataChannelTransport, meter: TransferMeter) {
            self.base = base
            self.meter = meter
            var c: AsyncStream<P2PTransportEvent>.Continuation!
            self.events = AsyncStream { c = $0 }
            self.cont = c
            self.pump = Task { [weak self] in
                for await ev in base.events {
                    guard let self else { break }
                    self.meter.recordBuffered(base.bufferedAmount)
                    if case .dataChannelMessage(let data) = ev {
                        self.meter.recordIn(data.count)
                    }
                    self.cont.yield(ev)
                }
                self?.cont.finish()
            }
        }

        var isOpen: Bool { base.isOpen }
        var bufferedAmount: Int { base.bufferedAmount }
        var negotiatedMaxMessageSize: Int { base.negotiatedMaxMessageSize }
        var localSDP: String? { base.localSDP }
        var remoteSDP: String? { base.remoteSDP }
        var selectedRoute: P2PTransportRoute? { base.selectedRoute }
        func startOffer(channelLabel: String) throws { try base.startOffer(channelLabel: channelLabel) }
        func setRemoteDescription(sdp: String, type: String) throws { try base.setRemoteDescription(sdp: sdp, type: type) }
        func addRemoteCandidate(candidate: String, sdpMid: String?) throws { try base.addRemoteCandidate(candidate: candidate, sdpMid: sdpMid) }
        func setBufferedAmountLowThreshold(_ bytes: Int) { base.setBufferedAmountLowThreshold(bytes) }
        func waitForDrain(timeoutSeconds: TimeInterval) async { await base.waitForDrain(timeoutSeconds: timeoutSeconds) }

        func send(_ data: Data) throws {
            meter.recordOut(data.count)
            try base.send(data)
            meter.recordBuffered(base.bufferedAmount)
        }

        func close() {
            lock.withLock {}
            pump?.cancel()
            cont.finish()
            base.close()
        }
    }

    final class TransferMeter: @unchecked Sendable {
        private let lock = NSLock()
        private var _bytesIn: Int64 = 0
        private var _bytesOut: Int64 = 0
        private var _maxBufferedBytes = 0
        private var _firstInNs: UInt64 = 0
        private var _lastInNs: UInt64 = 0
        private var _completedRounds = 0
        private var _sha256VerifiedRounds = 0
        private var _firstError: String?

        // Count only 100 ms intervals containing inbound traffic, excluding gaps between rounds.
        private var arrivals: [UInt64] = []
        func activeMs(from start: UInt64, to end: UInt64) -> Double {
            lock.withLock {
                let width: UInt64 = 100_000_000
                let bins = Set(arrivals.lazy.filter { $0 >= start && $0 < end }.map { ($0 - start) / width })
                let ns = bins.reduce(UInt64(0)) { $0 + min(width, end - start - $1 * width) }
                return Double(ns) / 1e6
            }
        }

        func recordIn(_ count: Int) {
            let ts = nowNs()
            lock.withLock {
                _bytesIn += Int64(count)
                if count > 0 { arrivals.append(ts) }
                if _firstInNs == 0 { _firstInNs = ts }
                _lastInNs = ts
            }
        }

        func recordOut(_ count: Int) {
            lock.withLock { _bytesOut += Int64(count) }
        }

        func recordBuffered(_ amount: Int) {
            if amount > 0 {
                lock.withLock {
                    if amount > _maxBufferedBytes { _maxBufferedBytes = amount }
                }
            }
        }

        func recordRoundVerified() {
            lock.withLock {
                _completedRounds += 1
                _sha256VerifiedRounds += 1
            }
        }

        func recordError(_ msg: String) {
            lock.withLock {
                if _firstError == nil { _firstError = msg }
            }
        }

        struct Snap: Sendable {
            let bytesIn: Int64
            let bytesOut: Int64
            let maxBufferedBytes: Int
            let firstInNs: UInt64
            let lastInNs: UInt64
            let completedRounds: Int
            let sha256VerifiedRounds: Int
            let firstError: String?
        }

        func snapshot() -> Snap {
            lock.withLock {
                Snap(
                    bytesIn: _bytesIn, bytesOut: _bytesOut,
                    maxBufferedBytes: _maxBufferedBytes,
                    firstInNs: _firstInNs, lastInNs: _lastInNs,
                    completedRounds: _completedRounds,
                    sha256VerifiedRounds: _sha256VerifiedRounds,
                    firstError: _firstError
                )
            }
        }
    }

    // MARK: - Trackers

    actor SnapshotTracker {
        var latest: SharedSpaceGuestSession.Snapshot?
        var transport: MeteredSpaceTransport?
        var deviceId: String?
        private var revTimestamps: [UInt64: UInt64] = [:]
        private var revWaiters: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, any Error>, Task<Void, Never>)] = []
        private var moveResults: [String: String] = [:]
        private var moveWaiters: [String: (CheckedContinuation<String, any Error>, Task<Void, Never>)] = [:]

        func setTransport(_ t: MeteredSpaceTransport) { transport = t }
        func getTransport() -> MeteredSpaceTransport? { transport }
        func setDeviceId(_ id: String) { deviceId = id }
        func getDeviceId() -> String? { deviceId }
        func timestamp(forRevision rev: UInt64) -> UInt64? { revTimestamps[rev] }

        func update(_ snap: SharedSpaceGuestSession.Snapshot) {
            let ts = nowNs()
            latest = snap
            if revTimestamps[snap.revision] == nil {
                revTimestamps[snap.revision] = ts
            }
            var keep: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, any Error>, Task<Void, Never>)] = []
            for (target, cont, timer) in revWaiters {
                if snap.revision >= target {
                    timer.cancel()
                    cont.resume(returning: snap)
                } else {
                    keep.append((target, cont, timer))
                }
            }
            revWaiters = keep
        }

        func recordMoveResult(id: String, status: String) {
            moveResults[id] = status
            if let (cont, timer) = moveWaiters.removeValue(forKey: id) {
                timer.cancel()
                cont.resume(returning: status)
            }
        }

        private func failRevWaiter(target: UInt64, seconds: Double) {
            var keep: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, any Error>, Task<Void, Never>)] = []
            for entry in revWaiters {
                if entry.0 == target {
                    entry.1.resume(throwing: BenchFailure(line: #line, reason: "Timed out waiting for revision \(target) after \(seconds)s"))
                } else {
                    keep.append(entry)
                }
            }
            revWaiters = keep
        }

        private func failMoveWaiter(id: String, seconds: Double) {
            if let (cont, _) = moveWaiters.removeValue(forKey: id) {
                cont.resume(throwing: BenchFailure(line: #line, reason: "Timed out waiting for moveResult \(id) after \(seconds)s"))
            }
        }

        func wait(forRevision target: UInt64, timeoutSeconds: Double = 15) async throws -> SharedSpaceGuestSession.Snapshot {
            if let latest, latest.revision >= target { return latest }
            return try await withCheckedThrowingContinuation { cont in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(Int64(timeoutSeconds * 1000))) } catch { return }
                    await self?.failRevWaiter(target: target, seconds: timeoutSeconds)
                }
                revWaiters.append((target, cont, timer))
            }
        }

        func waitMoveResult(id: String, timeoutSeconds: Double = 10) async throws -> String {
            if let status = moveResults[id] { return status }
            return try await withCheckedThrowingContinuation { cont in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(Int64(timeoutSeconds * 1000))) } catch { return }
                    await self?.failMoveWaiter(id: id, seconds: timeoutSeconds)
                }
                moveWaiters[id] = (cont, timer)
            }
        }
    }

    actor DragTracker {
        private var events: [SharedSpaceGuestSession.DragEvent] = []
        private var waiters: [(
            id: UUID,
            status: String,
            kind: String,
            targetId: String,
            zoneId: String?,
            peerId: String?,
            token: String?,
            cont: CheckedContinuation<SharedSpaceGuestSession.DragEvent, any Error>,
            timer: Task<Void, Never>
        )] = []
        private var previewHook: (@Sendable (SharedSpaceGuestSession.DragEvent, UInt64) -> Void)?

        func setPreviewHook(_ hook: (@Sendable (SharedSpaceGuestSession.DragEvent, UInt64) -> Void)?) {
            previewHook = hook
        }

        func countEvents(matching pred: @Sendable (SharedSpaceGuestSession.DragEvent) -> Bool) -> Int {
            events.filter(pred).count
        }

        func record(_ event: SharedSpaceGuestSession.DragEvent) {
            let ts = nowNs()
            if event.status == "preview", let hook = previewHook {
                hook(event, ts)
            }
            events.append(event)
            var keep: typeof_waiters = []
            for w in waiters {
                let matches = w.status == event.status &&
                    w.kind == event.targetKind &&
                    w.targetId == event.itemID &&
                    (w.zoneId == nil || w.zoneId == event.zoneID) &&
                    (w.peerId == nil || w.peerId == event.peerID) &&
                    (w.token == nil || w.token == event.token)
                if matches {
                    w.timer.cancel()
                    w.cont.resume(returning: event)
                } else {
                    keep.append(w)
                }
            }
            waiters = keep
        }

        private typealias typeof_waiters = [(
            id: UUID,
            status: String,
            kind: String,
            targetId: String,
            zoneId: String?,
            peerId: String?,
            token: String?,
            cont: CheckedContinuation<SharedSpaceGuestSession.DragEvent, any Error>,
            timer: Task<Void, Never>
        )]

        private func failWaiter(_ id: UUID, desc: String) {
            guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
            let w = waiters.remove(at: idx)
            w.cont.resume(throwing: BenchFailure(line: #line, reason: "Timed out waiting for drag event \(desc)"))
        }

        func waitEvent(
            status: String,
            kind: String,
            targetId: String,
            zoneId: String? = nil,
            peerId: String? = nil,
            token: String? = nil,
            afterIndex: Int = 0,
            timeoutSeconds: Double = 6.0
        ) async throws -> (event: SharedSpaceGuestSession.DragEvent, index: Int) {
            if afterIndex < events.count {
                for idx in afterIndex..<events.count {
                    let ev = events[idx]
                    if status == ev.status && kind == ev.targetKind && targetId == ev.itemID &&
                        (zoneId == nil || zoneId == ev.zoneID) &&
                        (peerId == nil || peerId == ev.peerID) &&
                        (token == nil || token == ev.token) {
                        return (ev, idx)
                    }
                }
            }
            let wid = UUID()
            let desc = "\(status) \(kind):\(targetId) peer=\(peerId ?? "*") tok=\(token ?? "*")"
            let ev = try await withCheckedThrowingContinuation { cont in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(Int64(timeoutSeconds * 1000))) } catch { return }
                    await self?.failWaiter(wid, desc: desc)
                }
                waiters.append((wid, status, kind, targetId, zoneId, peerId, token, cont, timer))
            }
            let foundIdx = events.lastIndex {
                $0.status == ev.status && $0.targetKind == ev.targetKind && $0.itemID == ev.itemID &&
                    $0.peerID == ev.peerID && $0.token == ev.token
            } ?? events.count - 1
            return (ev, foundIdx)
        }

        func currentIndex() -> Int { events.count }
    }

    // MARK: - Sample Collector (thread-safe, zero wire overhead)

    final class SampleCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var startByKey: [String: UInt64] = [:]
        private var delays: [Double] = []
        private var firstInputNs: UInt64 = 0
        private var lastInputNs: UInt64 = 0
        private var attempts = 0
        private var sent = 0
        private var limiterSkips = 0
        private var sendRejected = 0

        func recordAttempt(key: String, at ts: UInt64) {
            lock.withLock {
                if attempts == 0 { firstInputNs = ts }
                lastInputNs = ts
                attempts += 1
                startByKey[key] = ts
            }
        }

        func markSent() {
            lock.withLock { sent += 1 }
        }

        func markLimiterSkip() {
            lock.withLock { limiterSkips += 1 }
        }

        func markSendRejected() {
            lock.withLock { sendRejected += 1 }
        }

        func recordArrival(key: String, at ts: UInt64) {
            lock.withLock {
                if let t0 = startByKey.removeValue(forKey: key) {
                    delays.append(msBetween(t0, ts))
                }
            }
        }

        func report(label: String, bytesOutA: Int, bytesInObs: Int) throws -> [String: Any] {
            let snap = lock.withLock {
                (attempts, sent, limiterSkips, sendRejected, firstInputNs, lastInputNs, delays)
            }
            let stats = try LatencyStats.from(snap.6, label: label)
            let spanSec = max(0.001, Double(snap.5 >= snap.4 ? snap.5 - snap.4 : 0) / 1e9)
            let hz = snap.0 > 1 ? Double(snap.0 - 1) / spanSec : 0.0
            let losses = max(0, snap.1 - stats.count)
            return [
                "attempts": snap.0,
                "sent": snap.1,
                "limiter_skips": snap.2,
                "send_rejected": snap.3,
                "delivered": stats.count,
                "losses": losses,
                "input_hz": round(hz, decimals: 2),
                "p50_ms": stats.p50Ms,
                "p95_ms": stats.p95Ms,
                "max_ms": stats.maxMs,
                "bytes_out_a": bytesOutA,
                "bytes_in_obs": bytesInObs,
            ]
        }
    }

    final class AckTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var finishStartNs: UInt64 = 0
        private var ackNs: UInt64 = 0
        private var ackOpId: String?

        func markFinishStart() {
            lock.withLock {
                finishStartNs = nowNs()
                ackNs = 0
                ackOpId = nil
            }
        }

        func recordAck(opId: String, ts: UInt64) {
            lock.withLock {
                if ackNs == 0 {
                    ackOpId = opId
                    ackNs = ts
                }
            }
        }

        func finishToAckMs(expectedOpId: String) -> Double? {
            lock.withLock {
                guard finishStartNs > 0, ackNs >= finishStartNs, ackOpId == expectedOpId else {
                    return nil
                }
                return msBetween(finishStartNs, ackNs)
            }
        }
    }

    // MARK: - OpLog & Store Inspection

    private static func inspectOpLog(store: SharedSpaceStore, spaceId: String) throws -> (
        total: Int,
        zoneMoves: [String: Int],
        itemMoves: [String: Int]
    ) {
        let doc = try store.loadSpaceDocument(spaceId: spaceId)!
        var zMoves: [String: Int] = [:]
        var iMoves: [String: Int] = [:]
        let decoder = JSONDecoder()
        for op in doc.opLog {
            if op.action == .moveZone,
               let payload = try? decoder.decode(SharedSpaceMoveZonePayload.self, from: Data(op.payloadJson.utf8)) {
                zMoves[payload.zoneId, default: 0] += 1
            } else if op.action == .moveItem || op.action == .moveCanvasItem,
                      let target = op.targetItemId {
                iMoves[target, default: 0] += 1
            }
        }
        return (doc.opLog.count, zMoves, iMoves)
    }

    private static func documentStamp(root: URL, spaceId: String) throws -> (UInt64, Date) {
        let file = root.appendingPathComponent("spaces/\(spaceId).json")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let inode = attrs[.systemFileNumber] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else {
            throw BenchFailure(line: #line, reason: "Missing document attributes for \(file.path)")
        }
        return (inode.uint64Value, modified)
    }

    // MARK: - Guest Connection Helper

    struct ConnectedGuest {
        let session: SharedSpaceGuestSession
        let snap: SnapshotTracker
        let drag: DragTracker
        let task: Task<Void, Never>

        func stop() async {
            task.cancel()
            await session.stop()
        }
    }

    private static func connectGuest(
        link: SharedSpaceInviteLink,
        name: String,
        pin: String,
        expectedRevision: UInt64,
        requireZoneDrag: Bool = true
    ) async throws -> ConnectedGuest {
        let snapTracker = SnapshotTracker()
        let dragTracker = DragTracker()
        let guest = try SharedSpaceGuestSession(link: link, name: name, pin: pin)
        #if DEBUG
        await guest.setDebugTransportWrapper { base in
            let w = MeteredSpaceTransport(base: base as! any SpaceCursorTransport)
            Task { await snapTracker.setTransport(w) }
            return w
        }
        #endif
        await guest.setDragHandler { ev in
            Task { await dragTracker.record(ev) }
        }
        let task = Task<Void, Never> {
            _ = try? await guest.runCatalog { ev in
                switch ev {
                case .admitted(let adm):
                    await snapTracker.setDeviceId(adm.identity.deviceId)
                case .snapshot(let s):
                    await snapTracker.update(s)
                case .moveResult(let id, let status):
                    await snapTracker.recordMoveResult(id: id, status: status)
                default:
                    break
                }
            }
        }
        let initSnap = try await snapTracker.wait(forRevision: expectedRevision, timeoutSeconds: 20)
        try require(initSnap.supportsZoneCommands, "\(name): missing zone_commands_version")
        try require(initSnap.supportsCursors, "\(name): missing cursor_version")
        try require(initSnap.supportsDrag, "\(name): missing drag_version")
        if requireZoneDrag {
            try require(initSnap.supportsZoneDrag, "\(name): missing zone_drag_version")
        }
        // Wait until cursor channel is open and SPACE_DRAG_SUBSCRIBE has been transmitted.
        var ready = false
        for _ in 0..<400 {
            if let t = await snapTracker.getTransport(), t.cursorOpen {
                let s = t.snapshot()
                if s.sawDragSubscribe && (!requireZoneDrag || s.sawZoneDragSubscribe) {
                    ready = true
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        try require(ready, "\(name): cursor channel or drag subscribe did not complete")
        // Brief settle so host processes SPACE_DRAG_SUBSCRIBE before any contention assertions.
        try await Task.sleep(for: .milliseconds(60))
        return ConnectedGuest(session: guest, snap: snapTracker, drag: dragTracker, task: task)
    }

    // MARK: - Host Setup Helper

    @MainActor
    private static func setupHost(
        port: Int,
        title: String,
        seed: (inout SharedSpaceDocument, String, String, Int64) throws -> Void
    ) async throws -> (URL, SharedSpacesManager, SharedSpaceHostSession, SharedSpaceStore, SharedSpaceDeviceIdentity, String, SharedSpaceInviteLink, String, UInt64) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dd-s32k-\(UUID().uuidString)")
        let keys = InMemorySharedSpaceKeyStore()
        let manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: keys)
        let host = try await manager.createHostedSpace(
            title: title, organizerName: "Host", temporary: true,
            origin: URL(string: "http://127.0.0.1:\(port)")!
        )
        let sid = manager.selectedSpaceId!
        let store = try SharedSpaceStore(directoryURL: root)
        let identity = try SharedSpaceDeviceIdentity.loadOrCreate(using: keys)
        var doc = try store.loadSpaceDocument(spaceId: sid)!.migratedToCanvas()
        let baseNow = Int64(Date().timeIntervalSince1970 * 1000)
        try seed(&doc, sid, identity.deviceId, baseNow)
        doc.space.catalogRevision += 1
        try store.saveSpaceDocument(doc)
        manager.reloadFromStore()
        await host.setManualApproval(false)
        let (invite, pin) = await host.invitation()
        return (root, manager, host, store, identity, sid, invite, pin, doc.space.catalogRevision)
    }

    // MARK: - Entry Point

    @MainActor
    static func main() async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        do {
            let args = CommandLine.arguments
            guard args.count >= 3, let port = Int(args[1]) else {
                throw BenchFailure(line: #line, reason: "Usage: BenchSpaceDrag <port> <contention|geometry|load|file-load> [cards]")
            }
            switch args[2] {
            case "contention":
                try await runContention(port: port)
            case "geometry":
                try await runGeometry(port: port)
            case "load":
                guard args.count == 4, let cards = Int(args[3]), [100, 1000, 10000].contains(cards) else {
                    throw BenchFailure(line: #line, reason: "Usage: BenchSpaceDrag <port> load <100|1000|10000>")
                }
                try await runLoadSuite(port: port, totalCards: cards)
            case "file-load":
                guard args.count == 4, let cards = Int(args[3]), cards == 10000 else {
                    throw BenchFailure(line: #line, reason: "Usage: BenchSpaceDrag <port> file-load 10000")
                }
                try await runFileLoadSuite(port: port, totalCards: cards)
            default:
                throw BenchFailure(line: #line, reason: "Unknown subcommand: \(args[2])")
            }
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }

    // MARK: - Stage 1: Contention, Fault Injection, TTL, Late Finish, Organizer, 100-child Zone, Nested, Disconnect

    @MainActor
    private static func runContention(port: Int) async throws {
        let (root, manager, host, store, identity, sid, invite, pin, initRev) = try await setupHost(port: port, title: "S32k Contention") { doc, sid, devId, now in
            doc.items.append(SpaceItem(
                itemId: "loose-1", spaceId: sid, kind: .note, authorDeviceId: devId,
                title: "Loose Note",
                boardPosition: SpaceBoardPosition(x: 100, y: 100, width: 200, height: 120, zIndex: 1),
                zoneId: nil, revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
            ))
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: "shared-zone", title: "Shared Zone", authorDeviceId: devId, revision: 1,
                boardPosition: SpaceBoardPosition(x: 200, y: 200, width: 600, height: 400, zIndex: 2)
            ))
            doc.items.append(SpaceItem(
                itemId: "child-1", spaceId: sid, kind: .note, authorDeviceId: devId,
                title: "Child 1",
                boardPosition: SpaceBoardPosition(x: 20.5, y: 30.25, width: 120, height: 80, zIndex: 3),
                zoneId: "shared-zone", revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
            ))
            doc.items.append(SpaceItem(
                itemId: "child-2", spaceId: sid, kind: .note, authorDeviceId: devId,
                title: "Child 2",
                boardPosition: SpaceBoardPosition(x: 200.5, y: 40.5, width: 120, height: 80, zIndex: 4),
                zoneId: "shared-zone", revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
            ))
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: "bulk-zone", title: "Bulk 100", authorDeviceId: devId, revision: 1,
                boardPosition: SpaceBoardPosition(x: 1000, y: 100, width: 1600, height: 1200, zIndex: 5)
            ))
            for i in 0..<100 {
                doc.items.append(SpaceItem(
                    itemId: "bulk-\(i)", spaceId: sid, kind: .note, authorDeviceId: devId,
                    title: "Bulk \(i)",
                    boardPosition: SpaceBoardPosition(
                        x: 16.0 + Double(i % 10) * 140.0,
                        y: 24.0 + Double(i / 10) * 100.0,
                        width: 120, height: 80, zIndex: i + 10
                    ),
                    zoneId: "bulk-zone", revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
                ))
            }
        }
        defer {
            withExtendedLifetime(manager) {}
            try? FileManager.default.removeItem(at: root)
        }

        let gA = try await connectGuest(link: invite, name: "RivalA", pin: pin, expectedRevision: initRev)
        let gB = try await connectGuest(link: invite, name: "RivalB", pin: pin, expectedRevision: initRev)
        let gObs = try await connectGuest(link: invite, name: "Observer", pin: pin, expectedRevision: initRev)
        let gDisc = try await connectGuest(link: invite, name: "DisconnectPeer", pin: pin, expectedRevision: initRev)
        defer {
            Task {
                await gA.stop(); await gB.stop(); await gObs.stop(); await gDisc.stop(); await host.stop()
            }
        }
        let idA = await gA.snap.getDeviceId()!
        let idB = await gB.snap.getDeviceId()!
        let idDisc = await gDisc.snap.getDeviceId()!
        let allThree = [gA, gB, gObs]

        func itemFrom(_ g: ConnectedGuest, _ id: String) async -> SharedSpaceGuestSession.CatalogItem {
            await g.snap.latest!.items.first { $0.itemId == id }!
        }
        func zoneFrom(_ g: ConnectedGuest, _ id: String) async -> SharedSpaceGuestSession.CatalogZone {
            await g.snap.latest!.zones.first { $0.zoneId == id }!
        }

        let ops0 = try inspectOpLog(store: store, spaceId: sid)
        var expectedRev = initRev
        var expectedOps = ops0.total
        var totalInjectedDrops = 0
        var totalInjectedReorders = 0

        // 1. Order A -> B: A wins, B denied, A cancels, 0 writes.
        let idxA0 = await gA.drag.currentIndex()
        let idxB0 = await gB.drag.currentIndex()
        let idxObs0 = await gObs.drag.currentIndex()
        try await gA.session.beginDrag(itemFrom(gA, "loose-1"))
        let tokAB = try await gA.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, afterIndex: idxA0).event.token
        try require(try await gB.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, token: tokAB, afterIndex: idxB0).event.token == tokAB)
        try require(try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, token: tokAB, afterIndex: idxObs0).event.token == tokAB)
        let bDeniedIdx = await gB.drag.currentIndex()
        try await gB.session.beginDrag(itemFrom(gB, "loose-1"))
        let bDenied = try await gB.drag.waitEvent(status: "denied", kind: "card", targetId: "loose-1", peerId: idB, token: "0", afterIndex: bDeniedIdx).event
        try require(bDenied.token == "0")
        let obsGrantsAB = await gObs.drag.countEvents { $0.status == "granted" && $0.itemID == "loose-1" }
        try require(obsGrantsAB == 1, "Observer saw \(obsGrantsAB) grants for A->B contention")
        try await gA.session.cancelDrag(token: tokAB)
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "loose-1", peerId: idA, token: tokAB)
        }
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps, "Order A->B wrote unexpectedly")

        // 2. Order B -> A + injected preview loss (#2) + reorder (#3,#4) + drop of final preview (#5).
        let tB = await gB.snap.getTransport()!
        let obsPreviewPre = await gObs.snap.getTransport()!.snapshot()
        let bPreviewPre = tB.snapshot()
        let idxA1 = await gA.drag.currentIndex()
        let idxB1 = await gB.drag.currentIndex()
        let idxObs1 = await gObs.drag.currentIndex()
        try await gB.session.beginDrag(itemFrom(gB, "loose-1"))
        let tokBA = try await gB.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idB, afterIndex: idxB1).event.token
        try require(tokBA != tokAB)
        _ = try await gA.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idB, token: tokBA, afterIndex: idxA1)
        _ = try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idB, token: tokBA, afterIndex: idxObs1)

        try await gA.session.beginDrag(itemFrom(gA, "loose-1"))
        let aDenied = try await gA.drag.waitEvent(status: "denied", kind: "card", targetId: "loose-1", peerId: idA, token: "0", afterIndex: idxA1).event
        try require(aDenied.token == "0")

        // Preview #1: delivered normally
        let obsPrevIdx = await gObs.drag.currentIndex()
        try require(await gB.session.previewDrag(token: tokBA, point: .init(x: 210.5, y: -30.25)))
        let p1 = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idB, token: tokBA, afterIndex: obsPrevIdx).event
        try require(p1.point == .init(x: 210.5, y: -30.25))

        // Preview #2: injected drop
        try await Task.sleep(for: .milliseconds(60))
        tB.armDropNextOutgoingPreviews(1)
        try require(await gB.session.previewDrag(token: tokBA, point: .init(x: 220.5, y: -40.25)))

        // Previews #3 & #4: injected reorder (#4 delivered before #3)
        try await Task.sleep(for: .milliseconds(60))
        tB.armReorderNextTwoOutgoingPreviews()
        try require(await gB.session.previewDrag(token: tokBA, point: .init(x: 230.5, y: -50.25)))
        try await Task.sleep(for: .milliseconds(60))
        try require(await gB.session.previewDrag(token: tokBA, point: .init(x: 240.5, y: -60.25)))
        let p4 = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idB, token: tokBA, afterIndex: obsPrevIdx + 1).event
        try require(p4.point == .init(x: 240.5, y: -60.25), "Expected #4 (240.5,-60.25), got \(String(describing: p4.point))")

        // Preview #5: injected drop of LAST preview frame
        try await Task.sleep(for: .milliseconds(60))
        tB.armDropNextOutgoingPreviews(1)
        try require(await gB.session.previewDrag(token: tokBA, point: .init(x: 250.5, y: -70.25)))
        try await Task.sleep(for: .milliseconds(120))

        // Verify 0 writes from previews & stale #3 did NOT overwrite #4.
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps)
        let obsDispBeforeFinish = await gObs.session.displayPosition(forItem: "loose-1")
        try require(obsDispBeforeFinish == .init(x: 240.5, y: -60.25), "Observer display wrong after reorder+last-drop: \(String(describing: obsDispBeforeFinish))")

        let bPreviewPost = tB.snapshot()
        let obsPreviewPost = await gObs.snap.getTransport()!.snapshot()
        let injectedDropsBA = bPreviewPost.injectedPreviewDrops - bPreviewPre.injectedPreviewDrops
        let injectedReordersBA = bPreviewPost.injectedPreviewReorders - bPreviewPre.injectedPreviewReorders
        let sentBA = bPreviewPost.previewSent - bPreviewPre.previewSent
        let deliveredObsBA = obsPreviewPost.previewReceived - obsPreviewPre.previewReceived
        // Each outgoing reorder sends seq k+1 before k back-to-back, so the host rejects the stale seq k.
        let naturalDropsBA = max(0, (sentBA - injectedDropsBA - injectedReordersBA) - deliveredObsBA)
        try require(sentBA == 5, "Expected 5 previews sent, got \(sentBA)")
        try require(injectedDropsBA == 2, "Expected 2 injected drops, got \(injectedDropsBA)")
        try require(injectedReordersBA == 1, "Expected 1 injected reorder, got \(injectedReordersBA)")
        try require(deliveredObsBA == 2, "Expected 2 previews delivered (#1 and #4), got \(deliveredObsBA)")
        try require(naturalDropsBA == 0, "Unexpected natural preview drops in contention test: \(naturalDropsBA)")
        totalInjectedDrops += injectedDropsBA
        totalInjectedReorders += injectedReordersBA

        // Finish B despite dropped final preview frame.
        let mvOp1 = try await gB.session.move(itemFrom(gB, "loose-1"), x: 315.75, y: -95.5, dragToken: tokBA)
        try require(try await gB.snap.waitMoveResult(id: mvOp1) == "applied")
        expectedRev += 1; expectedOps += 1
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "loose-1", peerId: idB, token: tokBA)
            let s = try await g.snap.wait(forRevision: expectedRev)
            let it = s.items.first { $0.itemId == "loose-1" }!
            try require(it.boardX == 315.75 && it.boardY == -95.5)
        }
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps)

        // 3. TTL expiry + re-grab by B + late finish of A during B's active grab.
        let idxA2 = await gA.drag.currentIndex()
        let idxB2 = await gB.drag.currentIndex()
        let idxObs2 = await gObs.drag.currentIndex()
        try await gA.session.beginDrag(itemFrom(gA, "loose-1"))
        let tokOld = try await gA.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, afterIndex: idxA2).event.token
        _ = try await gB.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, token: tokOld, afterIndex: idxB2)
        _ = try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idA, token: tokOld, afterIndex: idxObs2)
        try require(await gA.session.previewDrag(token: tokOld, point: .init(x: 400.25, y: 50.5)))
        _ = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idA, token: tokOld, afterIndex: idxObs2)
        // Wait for 2000 ms TTL expiry.
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "loose-1", peerId: idA, token: tokOld, timeoutSeconds: 5.0)
        }
        try require(await gObs.session.displayPosition(forItem: "loose-1") == .init(x: 315.75, y: -95.5))
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps)

        // B re-grabs with new token.
        let idxB3 = await gB.drag.currentIndex()
        let idxObs3 = await gObs.drag.currentIndex()
        try await gB.session.beginDrag(itemFrom(gB, "loose-1"))
        let tokNew = try await gB.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idB, afterIndex: idxB3).event.token
        try require(tokNew != tokOld)
        _ = try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idB, token: tokNew, afterIndex: idxObs3)
        try require(await gB.session.previewDrag(token: tokNew, point: .init(x: 450.25, y: 60.5)))
        let (_, pB1Idx) = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idB, token: tokNew, afterIndex: idxObs3)

        // Late finish from A with old token while B holds tokNew -> denied, B's lease stays active!
        let lateOp = try await gA.session.move(itemFrom(gA, "loose-1"), x: 999.0, y: 999.0, dragToken: tokOld)
        try require(try await gA.snap.waitMoveResult(id: lateOp) == "denied")
        let activeAfterLate = await host.activeDrags()
        try require(activeAfterLate.count == 1 && activeAfterLate[0].token == tokNew && activeAfterLate[0].peerID == idB,
                    "Old token affected new owner: \(activeAfterLate)")
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps)

        // B continues preview & finishes cleanly.
        try await Task.sleep(for: .milliseconds(60))
        try require(await gB.session.previewDrag(token: tokNew, point: .init(x: 475.5, y: 70.25)))
        let pB2 = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idB, token: tokNew, afterIndex: pB1Idx + 1).event
        try require(pB2.point == .init(x: 475.5, y: 70.25))
        let mvOp2 = try await gB.session.move(itemFrom(gB, "loose-1"), x: 480.25, y: 75.5, dragToken: tokNew)
        try require(try await gB.snap.waitMoveResult(id: mvOp2) == "applied")
        expectedRev += 1; expectedOps += 1
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "loose-1", peerId: idB, token: tokNew)
            let s = try await g.snap.wait(forRevision: expectedRev)
            let it = s.items.first { $0.itemId == "loose-1" }!
            try require(it.boardX == 480.25 && it.boardY == 75.5)
        }

        // 4. Organizer + 100-child bulk-zone (1 zone_delta per guest, 0 sync/pages).
        let bulkPreA = await gA.snap.getTransport()!.snapshot()
        let bulkPreB = await gB.snap.getTransport()!.snapshot()
        let bulkPreObs = await gObs.snap.getTransport()!.snapshot()
        let bulkObsIdx = await gObs.drag.currentIndex()
        let tokOrg = await host.beginOrganizerZoneDrag(zoneId: "bulk-zone", revision: 1)
        try require(tokOrg != nil, "Organizer failed to begin bulk-zone drag")
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "granted", kind: "zone", targetId: "bulk-zone", peerId: identity.deviceId, token: tokOrg!)
        }
        // Rival A denied while organizer holds bulk-zone.
        let aBulkDenIdx = await gA.drag.currentIndex()
        try await gA.session.beginZoneDrag(zoneFrom(gA, "bulk-zone"))
        _ = try await gA.drag.waitEvent(status: "denied", kind: "zone", targetId: "bulk-zone", peerId: idA, token: "0", afterIndex: aBulkDenIdx)
        // Organizer preview derives all 100 children on Observer with zero drift & 0 writes.
        try require(await host.previewOrganizerDrag(token: tokOrg!, point: .init(x: -120.5, y: 640.25)))
        _ = try await gObs.drag.waitEvent(status: "preview", kind: "zone", targetId: "bulk-zone", peerId: identity.deviceId, token: tokOrg!, afterIndex: bulkObsIdx)
        for i in 0..<100 {
            let p = await gObs.session.displayPosition(forItem: "bulk-\(i)")
            let expected = SpaceCursor.Point(
                x: -120.5 + 16.0 + Double(i % 10) * 140.0,
                y: 640.25 + 24.0 + Double(i / 10) * 100.0
            )
            try require(p == expected, "bulk-\(i) preview mismatch: \(String(describing: p)) vs \(expected)")
        }
        try require((try inspectOpLog(store: store, spaceId: sid)).total == expectedOps)
        let orgFin = await host.finishOrganizerZoneDrag(token: tokOrg!, zoneId: "bulk-zone", revision: 1, point: .init(x: -120.5, y: 640.25))
        expectedRev += 1; expectedOps += 1
        try require(orgFin.status == .applied && orgFin.revision == expectedRev)
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "zone", targetId: "bulk-zone", peerId: identity.deviceId, token: tokOrg!)
            let s = try await g.snap.wait(forRevision: expectedRev)
            let z = s.zones.first { $0.zoneId == "bulk-zone" }!
            try require(z.boardX == -120.5 && z.boardY == 640.25)
            for i in 0..<100 {
                let it = s.items.first { $0.itemId == "bulk-\(i)" }!
                try require(it.boardX == -120.5 + 16.0 + Double(i % 10) * 140.0 &&
                            it.boardY == 640.25 + 24.0 + Double(i / 10) * 100.0 &&
                            it.itemRevision == "1")
            }
        }
        try await Task.sleep(for: .milliseconds(120))
        for (name, g, pre) in [("A", gA, bulkPreA), ("B", gB, bulkPreB), ("Obs", gObs, bulkPreObs)] {
            let t = await g.snap.getTransport()!
            let post = t.snapshot()
            try require(t.zoneDeltas(for: "bulk-zone", since: pre) == 1, "\(name): expected 1 bulk-zone delta")
            try require(post.syncRequests == pre.syncRequests, "\(name): unexpected sync request on bulk-zone")
            try require(post.snapshotPages == pre.snapshotPages, "\(name): unexpected snapshot page on bulk-zone")
        }

        // 5. Nested card drag + organizer zone blocked + dropped last preview + reliable finish.
        let tA = await gA.snap.getTransport()!
        let nestedObsIdx = await gObs.drag.currentIndex()
        try await gA.session.beginDrag(itemFrom(gA, "child-1"))
        let tokNested = try await gA.drag.waitEvent(status: "granted", kind: "card", targetId: "child-1", zoneId: "shared-zone", peerId: idA).event.token
        _ = try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "child-1", zoneId: "shared-zone", peerId: idA, token: tokNested, afterIndex: nestedObsIdx)
        // Organizer cannot grab parent zone while A holds child-1.
        try require(await host.beginOrganizerZoneDrag(zoneId: "shared-zone", revision: 1) == nil)
        let nPre = tA.snapshot()
        try require(await gA.session.previewDrag(token: tokNested, point: .init(x: 245.5, y: 260.25)))
        _ = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "child-1", zoneId: "shared-zone", peerId: idA, token: tokNested, afterIndex: nestedObsIdx)
        try await Task.sleep(for: .milliseconds(60))
        tA.armDropNextOutgoingPreviews(1)
        try require(await gA.session.previewDrag(token: tokNested, point: .init(x: 299.5, y: 299.5)))
        totalInjectedDrops += tA.snapshot().injectedPreviewDrops - nPre.injectedPreviewDrops
        let nestedOutcome = try await gA.session.finishItemDrag(
            itemFrom(gA, "child-1"),
            zone: zoneFrom(gA, "shared-zone"),
            targetWorldOrigin: .init(x: 185.25, y: -44.75),
            dragToken: tokNested
        )
        expectedRev += 1; expectedOps += 1
        try require(nestedOutcome.status == "applied" && nestedOutcome.synced && nestedOutcome.revision == expectedRev)
        for g in allThree {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "child-1", zoneId: "shared-zone", peerId: idA, token: tokNested)
            let s = try await g.snap.wait(forRevision: expectedRev)
            let it = s.items.first { $0.itemId == "child-1" }!
            try require(it.boardX == 185.25 && it.boardY == -44.75)
        }

        // 6. Rollback on abrupt disconnect of DisconnectPeer.
        _ = try await gDisc.snap.wait(forRevision: expectedRev)
        let dObsIdx = await gObs.drag.currentIndex()
        try await gDisc.session.beginDrag(itemFrom(gDisc, "loose-1"))
        let tokDisc = try await gDisc.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idDisc).event.token
        _ = try await gObs.drag.waitEvent(status: "granted", kind: "card", targetId: "loose-1", peerId: idDisc, token: tokDisc, afterIndex: dObsIdx)
        try require(await gDisc.session.previewDrag(token: tokDisc, point: .init(x: -888.5, y: 777.25)))
        _ = try await gObs.drag.waitEvent(status: "preview", kind: "card", targetId: "loose-1", peerId: idDisc, token: tokDisc, afterIndex: dObsIdx)
        try require(await gObs.session.displayPosition(forItem: "loose-1") == .init(x: -888.5, y: 777.25))
        let opsBeforeDisc = (try inspectOpLog(store: store, spaceId: sid)).total
        await gDisc.stop()
        for g in [gB, gObs] {
            _ = try await g.drag.waitEvent(status: "released", kind: "card", targetId: "loose-1", peerId: idDisc, token: tokDisc, timeoutSeconds: 5.0)
        }
        try require(await gObs.session.displayPosition(forItem: "loose-1") == .init(x: 480.25, y: 75.5))
        try require((try inspectOpLog(store: store, spaceId: sid)).total == opsBeforeDisc)
        let finalActive = await host.activeDrags()
        try require(finalActive.isEmpty, "Leaked drag leases after contention: \(finalActive)")

        try emitJSON([
            "stage": "contention",
            "ok": true,
            "injected_drops": totalInjectedDrops,
            "injected_reorders": totalInjectedReorders,
            "natural_drops": 0,
            "oplog_delta": (try inspectOpLog(store: store, spaceId: sid)).total - ops0.total,
            "active_drags_end": finalActive.count,
            "peak_rss_mib": peakRSSMiB(),
        ])
    }

    // MARK: - Stage 2: Different Viewport Scales/Pans, Negative & Fractional World Coordinates, Zero Child Drift

    @MainActor
    private static func runGeometry(port: Int) async throws {
        let nondyadicOrigin = SpaceCursor.Point(x: -314.159265, y: -271.828182)
        let nondyadicLocals: [(String, SpaceCursor.Point)] = [
            ("nd-0", .init(x: -45.3, y: 12.7)),
            ("nd-1", .init(x: 0.1, y: -0.2)),
            ("nd-2", .init(x: 123.456, y: -78.901)),
            ("nd-3", .init(x: -0.333333, y: 0.666667)),
            ("nd-4", .init(x: -999.125, y: -444.875)),
            ("nd-5", .init(x: 512.14159, y: -256.27182)),
            ("nd-6", .init(x: -17.05, y: -23.09)),
            ("nd-7", .init(x: 88.88, y: 77.77)),
            ("nd-8", .init(x: -1.1111, y: 2.2222)),
            ("nd-9", .init(x: 300.005, y: -150.005)),
        ]
        let exactOrigin = SpaceCursor.Point(x: -128.25, y: 64.5)
        let exactLocal = SpaceCursor.Point(x: -15.25, y: 30.75)

        let (root, manager, host, store, _, sid, invite, pin, initRev) = try await setupHost(port: port, title: "S32k Geometry") { doc, sid, devId, now in
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: "geo-zone", title: "Geo NonDyadic", authorDeviceId: devId, revision: 1,
                boardPosition: SpaceBoardPosition(x: nondyadicOrigin.x, y: nondyadicOrigin.y, width: 1200, height: 900, zIndex: 1)
            ))
            for (idx, (cid, pt)) in nondyadicLocals.enumerated() {
                doc.items.append(SpaceItem(
                    itemId: cid, spaceId: sid, kind: .note, authorDeviceId: devId, title: cid,
                    boardPosition: SpaceBoardPosition(x: pt.x, y: pt.y, width: 100, height: 60, zIndex: idx + 10),
                    zoneId: "geo-zone", revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
                ))
            }
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: "geo-zone-exact", title: "Geo Dyadic", authorDeviceId: devId, revision: 1,
                boardPosition: SpaceBoardPosition(x: exactOrigin.x, y: exactOrigin.y, width: 400, height: 300, zIndex: 2)
            ))
            doc.items.append(SpaceItem(
                itemId: "ex-0", spaceId: sid, kind: .note, authorDeviceId: devId, title: "ex-0",
                boardPosition: SpaceBoardPosition(x: exactLocal.x, y: exactLocal.y, width: 100, height: 60, zIndex: 30),
                zoneId: "geo-zone-exact", revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
            ))
        }
        defer {
            withExtendedLifetime(manager) {}
            try? FileManager.default.removeItem(at: root)
        }

        let gA = try await connectGuest(link: invite, name: "AuthorA", pin: pin, expectedRevision: initRev)
        let gObs = try await connectGuest(link: invite, name: "Observer", pin: pin, expectedRevision: initRev)
        defer { Task { await gA.stop(); await gObs.stop(); await host.stop() } }
        let idA = await gA.snap.getDeviceId()!

        // Affine viewport transforms matching SharedSpacesView.swift:
        //   screen = world * zoom + pan; world = (screen - pan) / zoom
        func worldToScreen(_ p: SpaceCursor.Point, zoom: Double, pan: SpaceCursor.Point) -> SpaceCursor.Point {
            .init(x: p.x * zoom + pan.x, y: p.y * zoom + pan.y)
        }
        func screenToWorld(_ s: SpaceCursor.Point, zoom: Double, pan: SpaceCursor.Point) -> SpaceCursor.Point {
            .init(x: (s.x - pan.x) / zoom, y: (s.y - pan.y) / zoom)
        }
        func maxAbsErr(_ a: SpaceCursor.Point, _ b: SpaceCursor.Point) -> Double {
            max(abs(a.x - b.x), abs(a.y - b.y))
        }

        let zoomA = 0.35, panA = SpaceCursor.Point(x: -412.75, y: 288.5)
        let zoomObs = 2.2, panObs = SpaceCursor.Point(x: 195.25, y: -630.125)
        let zoomHost = 1.35, panHost = SpaceCursor.Point(x: -50.0, y: 75.0)
        let initDoc = try store.loadSpaceDocument(spaceId: sid)!
        let ops0 = try inspectOpLog(store: store, spaceId: sid).total

        // 120 preview steps on non-dyadic zone.
        let ndZone = await gA.snap.latest!.zones.first { $0.zoneId == "geo-zone" }!
        let ndObsBase = await gObs.drag.currentIndex()
        let ndTok = try await {
            try await gA.session.beginZoneDrag(ndZone)
            return try await gA.drag.waitEvent(status: "granted", kind: "zone", targetId: "geo-zone", peerId: idA).event.token
        }()
        // Wait for the reliable granted barrier on Observer before sending unordered previews.
        let (_, ndGrantIdx) = try await gObs.drag.waitEvent(status: "granted", kind: "zone", targetId: "geo-zone", peerId: idA, token: ndTok, afterIndex: ndObsBase)
        var ndNextIdx = ndGrantIdx + 1
        var maxPreviewWorldErrND = 0.0
        var maxPreviewScreenErrObs = 0.0
        var maxPreviewWorldErrHost = 0.0
        var firstStepErr = 0.0
        var lastStepErr = 0.0
        let confirmedNDChildren: [(String, SpaceCursor.Point)] = nondyadicLocals.map { ($0.0, .init(x: nondyadicOrigin.x + $0.1.x, y: nondyadicOrigin.y + $0.1.y)) }
        var deliveredND = 0

        for step in 1...120 {
            let s0 = worldToScreen(nondyadicOrigin, zoom: zoomA, pan: panA)
            let dragDeltaScreen = SpaceCursor.Point(x: Double(step) * -3.17, y: Double(step) * 2.41)
            let sNext = SpaceCursor.Point(x: s0.x + dragDeltaScreen.x, y: s0.y + dragDeltaScreen.y)
            let wAuthor = screenToWorld(sNext, zoom: zoomA, pan: panA)
            let sent = await gA.session.previewDrag(token: ndTok, point: wAuthor)
            if sent {
                let (ev, evIdx) = try await gObs.drag.waitEvent(status: "preview", kind: "zone", targetId: "geo-zone", peerId: idA, token: ndTok, afterIndex: ndNextIdx, timeoutSeconds: 4.0)
                ndNextIdx = evIdx + 1
                deliveredND += 1
                let obsZonePt = await gObs.session.displayPosition(forZone: "geo-zone")!
                try require(obsZonePt == ev.point)
                var stepMax = 0.0
                for (cid, confirmedWorld) in confirmedNDChildren {
                    let expected = SpaceDrag.childDisplayPosition(confirmedChild: confirmedWorld, confirmedZone: nondyadicOrigin, previewZone: wAuthor)
                    let obsChild = await gObs.session.displayPosition(forItem: cid)!
                    let errObs = maxAbsErr(obsChild, expected)
                    stepMax = max(stepMax, errObs)
                    maxPreviewWorldErrND = max(maxPreviewWorldErrND, errObs)
                    let obsScr = worldToScreen(obsChild, zoom: zoomObs, pan: panObs)
                    let obsRT = screenToWorld(obsScr, zoom: zoomObs, pan: panObs)
                    maxPreviewScreenErrObs = max(maxPreviewScreenErrObs, maxAbsErr(obsRT, obsChild) * zoomObs)
                    let hostChild = await host.displayPosition(forItem: cid, in: initDoc)!
                    maxPreviewWorldErrHost = max(maxPreviewWorldErrHost, maxAbsErr(hostChild, expected))
                    // Check host screen round-trip stays within tolerance.
                    let hostRT = screenToWorld(worldToScreen(hostChild, zoom: zoomHost, pan: panHost), zoom: zoomHost, pan: panHost)
                    try require(maxAbsErr(hostRT, hostChild) <= 1e-11)
                }
                if deliveredND == 1 { firstStepErr = stepMax }
                lastStepErr = stepMax
            }
            try await Task.sleep(for: .milliseconds(55))
        }
        try require(deliveredND >= 100, "Expected >=100 delivered non-dyadic preview steps, got \(deliveredND)")
        try require(maxPreviewWorldErrND <= 1e-11, "Non-dyadic preview world err too high: \(maxPreviewWorldErrND)")
        try require(maxPreviewScreenErrObs <= 3e-11, "Observer screen round-trip err too high: \(maxPreviewScreenErrObs)")
        try require((try inspectOpLog(store: store, spaceId: sid)).total == ops0, "Geometry previews must not write")

        // Finish non-dyadic zone and cross-check all 3 independent production paths.
        let finalND = SpaceCursor.Point(x: -1234.5678, y: -89.1234)
        let preGeoA = await gA.snap.getTransport()!.snapshot()
        let preGeoObs = await gObs.snap.getTransport()!.snapshot()
        let ndFin = try await gA.session.finishZoneDrag(ndZone, worldOrigin: SpaceCanvasPoint(x: finalND.x, y: finalND.y), dragToken: ndTok)
        var expectedRev = initRev + 1
        try require(ndFin.status == "applied" && ndFin.synced && ndFin.revision == expectedRev)
        let snapA_ND = try await gA.snap.wait(forRevision: expectedRev)
        let snapObs_ND = try await gObs.snap.wait(forRevision: expectedRev)
        try await Task.sleep(for: .milliseconds(120))
        try require((await gA.snap.getTransport()!).zoneDeltas(for: "geo-zone", since: preGeoA) == 1)
        try require((await gObs.snap.getTransport()!).zoneDeltas(for: "geo-zone", since: preGeoObs) == 1)
        try require((await gA.snap.getTransport()!).snapshot().syncRequests == preGeoA.syncRequests)
        try require((await gObs.snap.getTransport()!).snapshot().snapshotPages == preGeoObs.snapshotPages)
        let hostDocND = try store.loadSpaceDocument(spaceId: sid)!
        var maxConfirmedErrND = 0.0
        for ((cid, localPt), (_, confirmedWorld)) in zip(nondyadicLocals, confirmedNDChildren) {
            let modelPt = SpaceDrag.childDisplayPosition(confirmedChild: confirmedWorld, confirmedZone: nondyadicOrigin, previewZone: finalND)
            let storeItem = hostDocND.items.first { $0.itemId == cid }!
            let storeWorld = hostDocND.worldPosition(for: storeItem)!
            let guestAItem = snapA_ND.items.first { $0.itemId == cid }!
            let guestObsItem = snapObs_ND.items.first { $0.itemId == cid }!
            let exactWorld = SpaceCursor.Point(x: finalND.x + localPt.x, y: finalND.y + localPt.y)
            maxConfirmedErrND = max(
                maxConfirmedErrND,
                maxAbsErr(.init(x: storeWorld.x, y: storeWorld.y), exactWorld),
                maxAbsErr(.init(x: storeWorld.x, y: storeWorld.y), modelPt),
                maxAbsErr(.init(x: guestAItem.boardX!, y: guestAItem.boardY!), .init(x: storeWorld.x, y: storeWorld.y)),
                maxAbsErr(.init(x: guestObsItem.boardX!, y: guestObsItem.boardY!), .init(x: storeWorld.x, y: storeWorld.y))
            )
        }
        try require(maxConfirmedErrND <= 1e-11, "Non-dyadic confirmed err too high: \(maxConfirmedErrND)")

        // 20 preview steps + finish on dyadic exact zone (zero-error check).
        let exZone = await gA.snap.latest!.zones.first { $0.zoneId == "geo-zone-exact" }!
        let exObsBase = await gObs.drag.currentIndex()
        let exTok = try await {
            try await gA.session.beginZoneDrag(exZone)
            return try await gA.drag.waitEvent(status: "granted", kind: "zone", targetId: "geo-zone-exact", peerId: idA).event.token
        }()
        // Wait for the reliable granted barrier on Observer before sending unordered previews.
        let (_, exGrantIdx) = try await gObs.drag.waitEvent(status: "granted", kind: "zone", targetId: "geo-zone-exact", peerId: idA, token: exTok, afterIndex: exObsBase)
        var exNextIdx = exGrantIdx + 1
        var maxPreviewWorldErrExact = 0.0
        var deliveredEx = 0
        for step in 1...20 {
            let wPt = SpaceCursor.Point(x: exactOrigin.x - Double(step) * 4.25, y: exactOrigin.y + Double(step) * 2.5)
            if await gA.session.previewDrag(token: exTok, point: wPt) {
                let (_, evIdx) = try await gObs.drag.waitEvent(status: "preview", kind: "zone", targetId: "geo-zone-exact", peerId: idA, token: exTok, afterIndex: exNextIdx)
                exNextIdx = evIdx + 1
                deliveredEx += 1
                let obsChild = await gObs.session.displayPosition(forItem: "ex-0")!
                let expected = SpaceCursor.Point(x: wPt.x + exactLocal.x, y: wPt.y + exactLocal.y)
                maxPreviewWorldErrExact = max(maxPreviewWorldErrExact, maxAbsErr(obsChild, expected))
            }
            try await Task.sleep(for: .milliseconds(55))
        }
        try require(deliveredEx >= 15 && maxPreviewWorldErrExact == 0.0, "Dyadic preview err non-zero: \(maxPreviewWorldErrExact)")
        let finalEx = SpaceCursor.Point(x: -256.75, y: -99.5)
        let exFin = try await gA.session.finishZoneDrag(exZone, worldOrigin: SpaceCanvasPoint(x: finalEx.x, y: finalEx.y), dragToken: exTok)
        expectedRev += 1
        try require(exFin.status == "applied" && exFin.synced && exFin.revision == expectedRev)
        let snapObsEx = try await gObs.snap.wait(forRevision: expectedRev)
        let exItemObs = snapObsEx.items.first { $0.itemId == "ex-0" }!
        let maxConfirmedErrExact = maxAbsErr(.init(x: exItemObs.boardX!, y: exItemObs.boardY!), .init(x: finalEx.x + exactLocal.x, y: finalEx.y + exactLocal.y))
        try require(maxConfirmedErrExact == 0.0, "Dyadic confirmed err non-zero: \(maxConfirmedErrExact)")

        // Nested child drag round-trip world -> local -> world.
        let latestA = await gA.snap.latest!
        let ndChild = latestA.items.first { $0.itemId == "nd-0" }!
        let ndZoneAfter = latestA.zones.first { $0.zoneId == "geo-zone" }!
        try await gA.session.beginDrag(ndChild)
        let cTok = try await gA.drag.waitEvent(status: "granted", kind: "card", targetId: "nd-0", zoneId: "geo-zone", peerId: idA).event.token
        let childTarget = SpaceCursor.Point(x: -1300.3333, y: -150.6667)
        let cFin = try await gA.session.finishItemDrag(ndChild, zone: ndZoneAfter, targetWorldOrigin: SpaceCanvasPoint(x: childTarget.x, y: childTarget.y), dragToken: cTok)
        expectedRev += 1
        try require(cFin.status == "applied" && cFin.synced && cFin.revision == expectedRev)
        let snapAC = try await gA.snap.wait(forRevision: expectedRev)
        let snapObsC = try await gObs.snap.wait(forRevision: expectedRev)
        let hostDocC = try store.loadSpaceDocument(spaceId: sid)!
        let hostWorldC = hostDocC.worldPosition(for: hostDocC.items.first { $0.itemId == "nd-0" }!)!
        let nestedRTe = max(
            maxAbsErr(.init(x: hostWorldC.x, y: hostWorldC.y), childTarget),
            maxAbsErr(.init(x: snapAC.items.first { $0.itemId == "nd-0" }!.boardX!, y: snapAC.items.first { $0.itemId == "nd-0" }!.boardY!), childTarget),
            maxAbsErr(.init(x: snapObsC.items.first { $0.itemId == "nd-0" }!.boardX!, y: snapObsC.items.first { $0.itemId == "nd-0" }!.boardY!), childTarget)
        )
        try require(nestedRTe <= 1e-11, "Nested child world->local->world err too high: \(nestedRTe)")

        try emitJSON([
            "stage": "geometry",
            "ok": true,
            "steps_nondyadic": deliveredND,
            "steps_dyadic": deliveredEx,
            "max_preview_world_err_nondyadic": maxPreviewWorldErrND,
            "max_preview_world_err_host": maxPreviewWorldErrHost,
            "max_preview_screen_err_obs_px": maxPreviewScreenErrObs,
            "max_preview_world_err_dyadic": maxPreviewWorldErrExact,
            "first_step_err": firstStepErr,
            "last_step_err": lastStepErr,
            "max_confirmed_err_nondyadic": maxConfirmedErrND,
            "max_confirmed_err_dyadic": maxConfirmedErrExact,
            "nested_roundtrip_err": nestedRTe,
            "zoom_author": zoomA,
            "zoom_observer": zoomObs,
            "zoom_host": zoomHost,
            "peak_rss_mib": peakRSSMiB(),
        ])
    }

    // MARK: - Shared Board Seeding & Load Measurement Core

    private static func seedBoard(
        doc: inout SharedSpaceDocument,
        sid: String,
        devId: String,
        now: Int64,
        totalCards: Int
    ) {
        let zoneCount = totalCards == 100 ? 2 : totalCards / 100
        let cardsPerZone = totalCards / zoneCount
        for z in 0..<zoneCount {
            let zId = "zone-\(z)"
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: zId, title: "Zone \(z)", authorDeviceId: devId, revision: 1,
                boardPosition: SpaceBoardPosition(
                    x: Double((z % 10) * 1800), y: Double((z / 10) * 1400),
                    width: 1600, height: 1200, zIndex: z
                )
            ))
            for i in 0..<cardsPerZone {
                doc.items.append(SpaceItem(
                    itemId: "z\(z)-c\(i)", spaceId: sid, kind: .note, authorDeviceId: devId,
                    title: "Card \(z)-\(i)",
                    boardPosition: SpaceBoardPosition(
                        x: 16.0 + Double(i % 10) * 140.0,
                        y: 24.0 + Double(i / 10) * 100.0,
                        width: 120, height: 80, zIndex: i
                    ),
                    zoneId: zId, revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false
                ))
            }
        }
    }

    private final class BgWriteCounter: @unchecked Sendable {
        let lock = NSLock()
        private var count = 0
        private var error: String?
        func inc() { lock.withLock { count += 1 } }
        func fail(_ msg: String) { lock.withLock { if error == nil { error = msg } } }
        func value() -> Int { lock.withLock { count } }
        func firstError() -> String? { lock.withLock { error } }
    }

    private static func runCursorTrajectory(
        gA: SharedSpaceGuestSession,
        gObs: SharedSpaceGuestSession,
        idA: String,
        tA: MeteredSpaceTransport,
        tObs: MeteredSpaceTransport,
        baseOffset: Int,
        attempts: Int,
        checkIdleDoc: (URL, String, SharedSpaceStore)? = nil
    ) async throws -> [String: Any] {
        let collector = SampleCollector()
        let stampBefore: (UInt64, Date)? = try checkIdleDoc.map { try documentStamp(root: $0.0, spaceId: $0.1) }
        let preA = tA.snapshot()
        let preObs = tObs.snapshot()

        await gObs.setCursorHandler { peerId, frame in
            let ts = nowNs()
            guard peerId == idA, let pt = frame?.point else { return }
            collector.recordArrival(key: "\(pt.x)", at: ts)
        }
        defer { Task { await gObs.setCursorHandler(nil) } }

        for i in 1...attempts {
            let x = Double(baseOffset + i) + 0.125
            let y = -50.25 - Double(i % 20) * 1.5
            collector.recordAttempt(key: "\(x)", at: nowNs())
            _ = await gA.publishCursor(.init(x: x, y: y))
            try await Task.sleep(for: .milliseconds(55))
        }
        try await Task.sleep(for: .milliseconds(350))
        await gObs.setCursorHandler(nil)

        let postA = tA.snapshot()
        let postObs = tObs.snapshot()
        if let (root, sid, _) = checkIdleDoc, let stampBefore {
            try require(try documentStamp(root: root, spaceId: sid) == stampBefore, "Idle cursor rewrote document")
            try require(postA.bytesIn == preA.bytesIn && postA.bytesOut == preA.bytesOut, "Idle cursor leaked onto catalog A")
            try require(postObs.bytesIn == preObs.bytesIn && postObs.bytesOut == preObs.bytesOut, "Idle cursor leaked onto catalog Obs")
        }
        // Compute exact wire-level sent/rejected/limiter-skip totals after async publisher timer drain.
        var report = try collector.report(
            label: "cursors",
            bytesOutA: postA.cursorBytesOut - preA.cursorBytesOut,
            bytesInObs: postObs.cursorBytesIn - preObs.cursorBytesIn
        )
        let wireSent = postA.cursorSent - preA.cursorSent
        let wireRejected = postA.cursorSendRejected - preA.cursorSendRejected
        let delivered = report["delivered"] as! Int
        report["sent"] = wireSent
        report["send_rejected"] = wireRejected
        report["limiter_skips"] = max(0, attempts - wireSent - wireRejected)
        report["losses"] = max(0, wireSent - delivered)
        return report
    }

    private static func runDragTrajectory(
        host: SharedSpaceHostSession,
        store: SharedSpaceStore,
        sid: String,
        gA: ConnectedGuest,
        gB: ConnectedGuest,
        gObs: ConnectedGuest,
        idA: String,
        tA: MeteredSpaceTransport,
        tB: MeteredSpaceTransport,
        tObs: MeteredSpaceTransport,
        z0Locals: [(String, Double, Double)],
        baseOffset: Int,
        cycles: Int,
        previewsPerCycle: Int,
        warmupOnly: Bool = false
    ) async throws -> (preview: [String: Any], finishAck: [String: Any], finishConvergeObs: [String: Any], finishConvergeAll: [String: Any], maxActiveDrags: Int) {
        let previewCollector = SampleCollector()
        let ackTracker = AckTracker()
        tA.setZoneResultHandler { opId, _, ts in ackTracker.recordAck(opId: opId, ts: ts) }
        defer { tA.setZoneResultHandler(nil) }

        await gObs.drag.setPreviewHook { ev, ts in
            guard ev.targetKind == "zone", ev.itemID == "zone-0", ev.peerID == idA, let pt = ev.point else { return }
            previewCollector.recordArrival(key: "\(ev.token):\(pt.x)", at: ts)
        }
        defer { Task { await gObs.drag.setPreviewHook(nil) } }

        var ackSamples: [Double] = []
        var obsConvSamples: [Double] = []
        var allConvSamples: [Double] = []
        var maxActiveDrags = 0

        for c in 0..<cycles {
            let zone0 = await gA.snap.latest!.zones.first { $0.zoneId == "zone-0" }!
            let obsIdx = await gObs.drag.currentIndex()
            let aIdx = await gA.drag.currentIndex()
            try await gA.session.beginZoneDrag(zone0)
            let tok = try await gA.drag.waitEvent(status: "granted", kind: "zone", targetId: "zone-0", peerId: idA, afterIndex: aIdx, timeoutSeconds: 10).event.token
            _ = try await gObs.drag.waitEvent(status: "granted", kind: "zone", targetId: "zone-0", peerId: idA, token: tok, afterIndex: obsIdx, timeoutSeconds: 10)
            maxActiveDrags = max(maxActiveDrags, await host.activeDrags().count)

            let opsBefore = try inspectOpLog(store: store, spaceId: sid).zoneMoves["zone-0", default: 0]
            let preA = tA.snapshot()
            let preB = tB.snapshot()
            let preObs = tObs.snapshot()

            for p in 1...previewsPerCycle {
                let x = Double(baseOffset + c * 100 + p) + 0.25
                let y = -10.5 - Double(p) * 1.25
                let preRej = tA.snapshot().cursorSendRejected
                let preSent = tA.snapshot().previewSent
                if !warmupOnly {
                    previewCollector.recordAttempt(key: "\(tok):\(x)", at: nowNs())
                }
                let ok = await gA.session.previewDrag(token: tok, point: .init(x: x, y: y))
                if !warmupOnly {
                    let post = tA.snapshot()
                    if post.previewSent > preSent {
                        previewCollector.markSent()
                    } else if post.cursorSendRejected > preRej {
                        previewCollector.markSendRejected()
                    } else if !ok {
                        previewCollector.markLimiterSkip()
                    } else {
                        previewCollector.markSent()
                    }
                }
                try await Task.sleep(for: .milliseconds(55))
            }

            try await Task.sleep(for: .milliseconds(150))
            let opsAfterPreview = try inspectOpLog(store: store, spaceId: sid).zoneMoves["zone-0", default: 0]
            try require(opsAfterPreview == opsBefore, "Preview caused a write on zone-0")

            let finalPt = SpaceCursor.Point(
                x: Double(baseOffset + c * 100 + previewsPerCycle + 1) + 0.5,
                y: -45.75 - Double(c) * 3.0
            )
            ackTracker.markFinishStart()
            let tFinish = nowNs()
            let outcome = try await gA.session.finishZoneDrag(
                zone0, worldOrigin: SpaceCanvasPoint(x: finalPt.x, y: finalPt.y), dragToken: tok,
                timeoutSeconds: 15, syncFallbackSeconds: 0.05
            )
            try require(outcome.status == "applied" && outcome.synced, "zone-0 finish failed: \(outcome)")
            let targetRev = outcome.revision!
            _ = try await gA.snap.wait(forRevision: targetRev, timeoutSeconds: 15)
            let snapObs = try await gObs.snap.wait(forRevision: targetRev, timeoutSeconds: 15)
            _ = try await gB.snap.wait(forRevision: targetRev, timeoutSeconds: 15)
            let tBRev = await gB.snap.timestamp(forRevision: targetRev) ?? nowNs()
            let tObsTs = await gObs.snap.timestamp(forRevision: targetRev) ?? nowNs()
            let tARev = await gA.snap.timestamp(forRevision: targetRev) ?? nowNs()

            if let ackMs = ackTracker.finishToAckMs(expectedOpId: outcome.id) {
                ackSamples.append(ackMs)
            }
            obsConvSamples.append(msBetween(tFinish, tObsTs))
            allConvSamples.append(msBetween(tFinish, max(tARev, tBRev, tObsTs)))

            _ = try await gA.drag.waitEvent(status: "released", kind: "zone", targetId: "zone-0", peerId: idA, token: tok, timeoutSeconds: 10)
            _ = try await gObs.drag.waitEvent(status: "released", kind: "zone", targetId: "zone-0", peerId: idA, token: tok, timeoutSeconds: 10)

            // Wait past the 50 ms ACK fallback timer and verify wire invariants.
            try await Task.sleep(for: .milliseconds(120))
            let opsAfterFinish = try inspectOpLog(store: store, spaceId: sid).zoneMoves["zone-0", default: 0]
            try require(opsAfterFinish == opsBefore + 1, "Expected exactly 1 zone-0 op, got \(opsAfterFinish - opsBefore)")

            let dA = tA.snapshot()
            let dB = tB.snapshot()
            let dObs = tObs.snapshot()
            try require(tA.zoneDeltas(for: "zone-0", since: preA) == 1, "A expected 1 zone-0 delta")
            try require(tB.zoneDeltas(for: "zone-0", since: preB) == 1, "B expected 1 zone-0 delta")
            try require(tObs.zoneDeltas(for: "zone-0", since: preObs) == 1, "Obs expected 1 zone-0 delta")
            try require(dA.syncRequests == preA.syncRequests && dA.snapshotPages == preA.snapshotPages, "A unexpected sync/page")
            try require(dB.syncRequests == preB.syncRequests && dB.snapshotPages == preB.snapshotPages, "B unexpected sync/page")
            try require(dObs.syncRequests == preObs.syncRequests && dObs.snapshotPages == preObs.snapshotPages, "Obs unexpected sync/page")

            // Exact coordinate check on Observer for zone-0 & all children.
            let z0Obs = snapObs.zones.first { $0.zoneId == "zone-0" }!
            try require(z0Obs.boardX == finalPt.x && z0Obs.boardY == finalPt.y, "Obs zone-0 coords mismatch")
            let obsMap: [String: SharedSpaceGuestSession.CatalogItem] = Dictionary(uniqueKeysWithValues: snapObs.items.filter { $0.zoneId == "zone-0" }.map { ($0.itemId, $0) })
            for (cid, lx, ly) in z0Locals {
                let it = obsMap[cid]!
                try require(it.boardX == finalPt.x + lx && it.boardY == finalPt.y + ly && it.itemRevision == "1",
                            "Child \(cid) coords/rev mismatch on Obs")
            }
            let remaining = await host.activeDrags()
            try require(remaining.isEmpty, "Leaked drag after finish: \(remaining)")
        }

        if warmupOnly {
            return ([:], [:], [:], [:], maxActiveDrags)
        }
        let previewStats = try previewCollector.report(
            label: "drag_preview",
            bytesOutA: tA.snapshot().previewBytesOut,
            bytesInObs: tObs.snapshot().previewBytesIn
        )
        let ackStats = try LatencyStats.from(ackSamples, label: "finish_to_ack")
        let obsConvStats = try LatencyStats.from(obsConvSamples, label: "finish_to_obs")
        let allConvStats = try LatencyStats.from(allConvSamples, label: "finish_to_all")
        return (
            previewStats,
            ["count": ackStats.count, "p50_ms": ackStats.p50Ms, "p95_ms": ackStats.p95Ms, "max_ms": ackStats.maxMs],
            ["count": obsConvStats.count, "p50_ms": obsConvStats.p50Ms, "p95_ms": obsConvStats.p95Ms, "max_ms": obsConvStats.maxMs],
            ["count": allConvStats.count, "p50_ms": allConvStats.p50Ms, "p95_ms": allConvStats.p95Ms, "max_ms": allConvStats.maxMs],
            maxActiveDrags
        )
    }

    // MARK: - Stage 3: Load Benchmark (100, 1000, 10000; idle + concurrent_writes ×2 on 10k)

    @MainActor
    private static func runLoadSuite(port: Int, totalCards: Int) async throws {
        let (root, manager, host, store, _, sid, invite, pin, initRev) = try await setupHost(port: port, title: "S32k Load \(totalCards)") { doc, sid, devId, now in
            seedBoard(doc: &doc, sid: sid, devId: devId, now: now, totalCards: totalCards)
        }
        defer {
            withExtendedLifetime(manager) {}
            try? FileManager.default.removeItem(at: root)
        }

        let seededDoc = try store.loadSpaceDocument(spaceId: sid)!
        let z0Locals: [(String, Double, Double)] = seededDoc.items
            .filter { $0.zoneId == "zone-0" }
            .map { ($0.itemId, $0.boardPosition!.x, $0.boardPosition!.y) }

        let gA = try await connectGuest(link: invite, name: "WriterA", pin: pin, expectedRevision: initRev)
        let gB = try await connectGuest(link: invite, name: "BgWriterB", pin: pin, expectedRevision: initRev)
        let gObs = try await connectGuest(link: invite, name: "Observer", pin: pin, expectedRevision: initRev)
        defer { Task { await gA.stop(); await gB.stop(); await gObs.stop(); await host.stop() } }

        let idA = await gA.snap.getDeviceId()!
        let tA = await gA.snap.getTransport()!
        let tB = await gB.snap.getTransport()!
        let tObs = await gObs.snap.getTransport()!

        let modes: [(String, Int, Bool)] = totalCards == 10000
            ? [("idle", 1, false), ("concurrent_writes", 1, true), ("concurrent_writes", 2, true)]
            : [("idle", 1, false), ("concurrent_writes", 1, true)]

        for (modeIdx, (mode, runNum, withBgWrites)) in modes.enumerated() {
            tA.resetMaxBuffered(); tB.resetMaxBuffered(); tObs.resetMaxBuffered()

            // Warmup (excluded from metrics).
            _ = try await runCursorTrajectory(gA: gA.session, gObs: gObs.session, idA: idA, tA: tA, tObs: tObs,
                                              baseOffset: 1000 + modeIdx * 10000, attempts: 15)
            _ = try await runDragTrajectory(host: host, store: store, sid: sid,
                                            gA: gA, gB: gB, gObs: gObs, idA: idA,
                                            tA: tA, tB: tB, tObs: tObs, z0Locals: z0Locals,
                                            baseOffset: 2000 + modeIdx * 10000, cycles: 1, previewsPerCycle: 15,
                                            warmupOnly: true)

            let bgCounter = BgWriteCounter()
            var bgTask: Task<Void, Never>?
            if withBgWrites {
                bgTask = Task {
                    var step = 0
                    while !Task.isCancelled {
                        step += 1
                        let pt = SpaceCanvasPoint(x: 1800.0 + Double(step % 10) * 15.25, y: Double(step % 5) * -12.5)
                        do {
                            let res = try await gB.session.sendZoneCommand(
                                .moveZone(zoneId: "zone-1", worldOrigin: pt),
                                timeoutSeconds: 15, syncFallbackSeconds: 0.05
                            )
                            if res.status == "applied" && res.synced {
                                bgCounter.inc()
                            } else {
                                bgCounter.fail("bg write unexpected status: \(res)")
                                return
                            }
                        } catch is CancellationError {
                            return
                        } catch {
                            bgCounter.fail("bg write error: \(error)")
                            return
                        }
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                }
                // Wait for first background write to start entering the pipeline.
                for _ in 0..<200 {
                    if bgCounter.value() >= 1 || bgCounter.firstError() != nil { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }

            let bgBeforeCursor = bgCounter.value()
            let idleDocCheck: (URL, String, SharedSpaceStore)? = withBgWrites ? nil : (root, sid, store)
            let cursorStats = try await runCursorTrajectory(
                gA: gA.session, gObs: gObs.session, idA: idA, tA: tA, tObs: tObs,
                baseOffset: 100_000 + modeIdx * 10_000, attempts: 120,
                checkIdleDoc: idleDocCheck
            )
            let bgCursorCount = bgCounter.value() - bgBeforeCursor

            let preDragPreviewBytesOutA = tA.snapshot().previewBytesOut
            let preDragPreviewBytesInObs = tObs.snapshot().previewBytesIn
            let bgBeforeDrag = bgCounter.value()
            var (previewStats, ackStats, obsConvStats, allConvStats, maxActiveDrags) = try await runDragTrajectory(
                host: host, store: store, sid: sid,
                gA: gA, gB: gB, gObs: gObs, idA: idA,
                tA: tA, tB: tB, tObs: tObs, z0Locals: z0Locals,
                baseOffset: 200_000 + modeIdx * 10_000, cycles: 5, previewsPerCycle: 24
            )
            previewStats["bytes_out_a"] = tA.snapshot().previewBytesOut - preDragPreviewBytesOutA
            previewStats["bytes_in_obs"] = tObs.snapshot().previewBytesIn - preDragPreviewBytesInObs
            let bgDragCount = bgCounter.value() - bgBeforeDrag

            if let bgTask {
                bgTask.cancel()
                await bgTask.value
                if let err = bgCounter.firstError() { throw BenchFailure(line: #line, reason: err) }
                try require(bgCursorCount > 0, "Expected >=1 background write during cursor window")
                try require(bgDragCount > 0, "Expected >=1 background write during drag window")
                // Allow any in-flight zone-1 delta to settle before next mode.
                try await Task.sleep(for: .milliseconds(250))
            }

            let maxBuf = max(
                tA.snapshot().maxCatalogBufferedBytes,
                tB.snapshot().maxCatalogBufferedBytes,
                tObs.snapshot().maxCatalogBufferedBytes
            )
            let endActive = await host.activeDrags().count
            try require(endActive == 0, "Leaked drag lease at end of \(mode)")

            try emitJSON([
                "stage": "load",
                "cards": totalCards,
                "mode": mode,
                "run": runNum,
                "ok": true,
                "cursor": cursorStats,
                "drag_preview": previewStats,
                "finish_to_ack": ackStats,
                "finish_to_obs_converge": obsConvStats,
                "finish_to_all_converge": allConvStats,
                "bg_writes_cursor": bgCursorCount,
                "bg_writes_drag": bgDragCount,
                "catalog_max_buffered_bytes": maxBuf,
                "host_active_drags_max": maxActiveDrags,
                "host_active_drags_end": endActive,
                "peak_rss_mib": peakRSSMiB(),
            ])
        }
    }

    // MARK: - Stage 4: Concurrent Real One-Shot P2P File Transfer on 10,000-card Board (×2 runs)

    @MainActor
    private static func runFileLoadSuite(port: Int, totalCards: Int) async throws {
        let (root, manager, host, store, _, sid, invite, pin, initRev) = try await setupHost(port: port, title: "S32k FileLoad \(totalCards)") { doc, sid, devId, now in
            seedBoard(doc: &doc, sid: sid, devId: devId, now: now, totalCards: totalCards)
        }
        defer {
            withExtendedLifetime(manager) {}
            try? FileManager.default.removeItem(at: root)
        }

        let seededDoc = try store.loadSpaceDocument(spaceId: sid)!
        let z0Locals: [(String, Double, Double)] = seededDoc.items
            .filter { $0.zoneId == "zone-0" }
            .map { ($0.itemId, $0.boardPosition!.x, $0.boardPosition!.y) }

        let fileSizeBytes = 640 * 1024 * 1024 // Keep one transfer flowing across both measured windows.
        let srcFileURL = root.appendingPathComponent("transfer-src.bin")
        let expectedSHA256 = try writeRandomFile(at: srcFileURL, byteCount: fileSizeBytes)
        let signalingURL = URL(string: "http://127.0.0.1:\(port)")!

        let gA = try await connectGuest(link: invite, name: "WriterA", pin: pin, expectedRevision: initRev)
        let gB = try await connectGuest(link: invite, name: "PeerB", pin: pin, expectedRevision: initRev)
        let gObs = try await connectGuest(link: invite, name: "Observer", pin: pin, expectedRevision: initRev)
        defer { Task { await gA.stop(); await gB.stop(); await gObs.stop(); await host.stop() } }

        let idA = await gA.snap.getDeviceId()!
        let tA = await gA.snap.getTransport()!
        let tB = await gB.snap.getTransport()!
        let tObs = await gObs.snap.getTransport()!

        for runNum in 1...2 {
            tA.resetMaxBuffered(); tB.resetMaxBuffered(); tObs.resetMaxBuffered()

            // Warmup before starting file transfer.
            _ = try await runCursorTrajectory(gA: gA.session, gObs: gObs.session, idA: idA, tA: tA, tObs: tObs,
                                              baseOffset: 300_000 + runNum * 10000, attempts: 15)
            _ = try await runDragTrajectory(host: host, store: store, sid: sid,
                                            gA: gA, gB: gB, gObs: gObs, idA: idA,
                                            tA: tA, tB: tB, tObs: tObs, z0Locals: z0Locals,
                                            baseOffset: 310_000 + runNum * 10000, cycles: 1, previewsPerCycle: 15,
                                            warmupOnly: true)

            // Start real one-shot P2P transfer loop (separate PeerConnection, STUN-only).
            let senderMeter = TransferMeter()
            let receiverMeter = TransferMeter()
            let senderFactory: P2PTransportFactory = { iceServers in
                let raw = try P2PLibDataChannelTransport(iceServers: iceServers, connectivity: P2PConnectivitySettings())
                return MeteredP2PTransport(base: raw, meter: senderMeter)
            }
            let receiverFactory: P2PTransportFactory = { iceServers in
                let raw = try P2PLibDataChannelTransport(iceServers: iceServers, connectivity: P2PConnectivitySettings())
                return MeteredP2PTransport(base: raw, meter: receiverMeter)
            }

            let shareManager = P2PShareSessionManager(baseURL: signalingURL, transportFactory: senderFactory)
            let resumeDir = root.appendingPathComponent("p2p-resume-r\(runNum)")
            let destRoot = root.appendingPathComponent("p2p-dest-r\(runNum)")
            try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
            let dlEngine = P2PDownloadEngine(
                transportFactory: receiverFactory,
                resumeStore: P2PResumeStore(baseDirectory: resumeDir),
                allowLoopback: true
            )

            let stopFlag = BgWriteCounter() // reuse atomic int (0=run, >0=stop)
            let transferLoop = Task {
                var round = 0
                while stopFlag.value() == 0 && !Task.isCancelled {
                    round += 1
                    let roundDest = destRoot.appendingPathComponent("round-\(round)")
                    do {
                        try FileManager.default.createDirectory(at: roundDest, withIntermediateDirectories: true)
                        let shareItem = try await shareManager.createShare(from: [srcFileURL])
                        let job = DownloadJob(
                            accountID: "p2p-bench",
                            remoteName: "bench",
                            providerID: .p2pShare,
                            engineID: .p2pShare,
                            resourceType: .file,
                            sourcePath: shareItem.sessionId,
                            name: srcFileURL.lastPathComponent,
                            isDirectory: false,
                            destinationURL: roundDest.appendingPathComponent(srcFileURL.lastPathComponent),
                            expectedSize: Int64(fileSizeBytes),
                            allowOverwrite: true,
                            transientSourceURL: shareItem.shareableURL
                        )
                        try await dlEngine.download(job: job) { _ in }
                        let deliveredURL = roundDest.appendingPathComponent(srcFileURL.lastPathComponent)
                        let gotSHA = try await Task.detached { try sha256Hex(of: deliveredURL) }.value
                        if gotSHA != expectedSHA256 {
                            receiverMeter.recordError("SHA-256 mismatch on round \(round)")
                            return
                        }
                        receiverMeter.recordRoundVerified()
                        try? FileManager.default.removeItem(at: roundDest)
                    } catch is CancellationError {
                        try? FileManager.default.removeItem(at: roundDest)
                        return
                    } catch {
                        if !Task.isCancelled {
                            receiverMeter.recordError("round \(round): \(error)")
                        }
                        try? FileManager.default.removeItem(at: roundDest)
                        return
                    }
                }
            }

            // Wait until actual payload bytes are flowing before starting measured streams.
            var flowing = false
            for _ in 0..<600 {
                let s = receiverMeter.snapshot()
                if s.bytesIn >= 65_536 { flowing = true; break }
                if let err = s.firstError { throw BenchFailure(line: #line, reason: "Transfer failed before overlap: \(err)") }
                try await Task.sleep(for: .milliseconds(25))
            }
            try require(flowing, "P2P file transfer did not start flowing within 15s")

            let tCursorStart = nowNs()
            let bytesCursorStart = receiverMeter.snapshot().bytesIn
            let cursorStats = try await runCursorTrajectory(
                gA: gA.session, gObs: gObs.session, idA: idA, tA: tA, tObs: tObs,
                baseOffset: 400_000 + runNum * 10_000, attempts: 120
            )
            let bytesCursorEnd = receiverMeter.snapshot().bytesIn
            let tCursorEnd = nowNs()

            let preDragPreviewBytesOutA = tA.snapshot().previewBytesOut
            let preDragPreviewBytesInObs = tObs.snapshot().previewBytesIn
            let tDragStart = nowNs()
            let bytesDragStart = receiverMeter.snapshot().bytesIn
            var (previewStats, ackStats, obsConvStats, allConvStats, maxActiveDrags) = try await runDragTrajectory(
                host: host, store: store, sid: sid,
                gA: gA, gB: gB, gObs: gObs, idA: idA,
                tA: tA, tB: tB, tObs: tObs, z0Locals: z0Locals,
                baseOffset: 500_000 + runNum * 10_000, cycles: 5, previewsPerCycle: 24
            )
            let bytesDragEnd = receiverMeter.snapshot().bytesIn
            let tDragEnd = nowNs()
            previewStats["bytes_out_a"] = tA.snapshot().previewBytesOut - preDragPreviewBytesOutA
            previewStats["bytes_in_obs"] = tObs.snapshot().previewBytesIn - preDragPreviewBytesInObs

            // Signal stop after at least one complete SHA-256 verified round.
            stopFlag.inc()
            let waitDeadline = nowNs() + 30_000_000_000
            while receiverMeter.snapshot().sha256VerifiedRounds == 0 && receiverMeter.snapshot().firstError == nil && nowNs() < waitDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if receiverMeter.snapshot().sha256VerifiedRounds == 0 {
                transferLoop.cancel()
                shareManager.shutdownAll()
                throw BenchFailure(line: #line, reason: "No SHA-256 verified transfer round completed: \(receiverMeter.snapshot().firstError ?? "timeout")")
            }
            // Cancel any extra round that started before stopFlag flipped.
            transferLoop.cancel()
            shareManager.shutdownAll()
            _ = await transferLoop.result

            let rSnap = receiverMeter.snapshot()
            let sSnap = senderMeter.snapshot()
            let overlapCursorBytes = max(0, bytesCursorEnd - bytesCursorStart)
            let overlapDragBytes = max(0, bytesDragEnd - bytesDragStart)
            let overlapCursorMs = round(receiverMeter.activeMs(from: tCursorStart, to: tCursorEnd), decimals: 2)
            let overlapDragMs = round(receiverMeter.activeMs(from: tDragStart, to: tDragEnd), decimals: 2)
            let totalTransferSec = max(0.001, msBetween(rSnap.firstInNs, rSnap.lastInNs) / 1000.0)
            let throughputMiBs = round((Double(rSnap.bytesIn) / (1024.0 * 1024.0)) / totalTransferSec, decimals: 2)

            try require(rSnap.firstError == nil, "Transfer error: \(rSnap.firstError ?? "")")
            try require(rSnap.sha256VerifiedRounds >= 1, "Missing SHA-256 verified round")
            try require(overlapCursorBytes > 0 && overlapCursorMs >= 0.5 * msBetween(tCursorStart, tCursorEnd),
                        "Insufficient cursor overlap: \(overlapCursorMs) ms, \(overlapCursorBytes) bytes")
            try require(overlapDragBytes > 0 && overlapDragMs >= 0.5 * msBetween(tDragStart, tDragEnd),
                        "Insufficient drag overlap: \(overlapDragMs) ms, \(overlapDragBytes) bytes")

            let maxCatBuf = max(
                tA.snapshot().maxCatalogBufferedBytes,
                tB.snapshot().maxCatalogBufferedBytes,
                tObs.snapshot().maxCatalogBufferedBytes
            )
            let endActive = await host.activeDrags().count
            try require(endActive == 0, "Leaked drag lease at end of file-load")

            try emitJSON([
                "stage": "file_load",
                "cards": totalCards,
                "mode": "file_transfer",
                "run": runNum,
                "ok": true,
                "cursor": cursorStats,
                "drag_preview": previewStats,
                "finish_to_ack": ackStats,
                "finish_to_obs_converge": obsConvStats,
                "finish_to_all_converge": allConvStats,
                "transfer": [
                    "mechanism": "P2PShareSessionManager+P2PDownloadEngine (one-shot)",
                    "peer_connection": "separate (downdone-p2p-v1)",
                    "direction": "sender_host_to_participant_a",
                    "file_size_bytes": fileSizeBytes,
                    "completed_rounds": rSnap.completedRounds,
                    "sha256_verified_rounds": rSnap.sha256VerifiedRounds,
                    "total_bytes_in": rSnap.bytesIn,
                    "total_bytes_out": sSnap.bytesOut,
                    "throughput_mib_s": throughputMiBs,
                    "cursor_window_ms": round(msBetween(tCursorStart, tCursorEnd), decimals: 2),
                    "overlap_cursor_ms": overlapCursorMs,
                    "overlap_cursor_bytes": overlapCursorBytes,
                    "drag_window_ms": round(msBetween(tDragStart, tDragEnd), decimals: 2),
                    "overlap_drag_ms": overlapDragMs,
                    "overlap_drag_bytes": overlapDragBytes,
                    "max_buffered_bytes_sender": sSnap.maxBufferedBytes,
                    "max_buffered_bytes_receiver": rSnap.maxBufferedBytes,
                ],
                "catalog_max_buffered_bytes": maxCatBuf,
                "host_active_drags_max": maxActiveDrags,
                "host_active_drags_end": endActive,
                "peak_rss_mib": peakRSSMiB(),
            ])

            try? FileManager.default.removeItem(at: resumeDir)
            try? FileManager.default.removeItem(at: destRoot)
        }
    }
}
