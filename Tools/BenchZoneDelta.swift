import Foundation

/// Repeatable A -> Host -> B live loopback WebRTC benchmark for `move_zone` with `zone_delta` v1.
/// Measures:
/// - end-to-end latency from `gA.sendZoneCommand(.moveZone("zone-0", ...))` until applied on `gB`
/// - separate host write cost (`signZoneCommand` + `applyZoneCommand`) and `zoneMoveDelta` build cost
/// - exact wire frame counts (`SPACE_CATALOG_CHANGED`, `zone_delta`, `SPACE_SYNC_REQUEST`,
///   `SPACE_CATALOG_SNAPSHOT` pages) and bytes received on both A and B (including past 50 ms ACK timer)
/// - exact coordinate verification on both A and B for `zone-0`, all 100 children, and untouched items
@main
struct BenchZoneDelta {
    // Optimized preconditions lose their diagnostics. Keep failures actionable
    // and unwind the benchmark's temporary store on an invalid sample.
    private struct InvalidSample: Error { let line: Int; let reason: String }
    private static func require(_ valid: Bool, _ reason: @autoclosure () -> String = "invalid sample",
                                line: Int = #line) throws {
        if !valid { throw InvalidSample(line: line, reason: reason()) }
    }

    struct Counters: Sendable {
        var syncRequests = 0
        var snapshotPages = 0
        var catalogChanges = 0
        var zoneDeltas = 0
        var bytesIn = 0
        var bytesOut = 0
    }

    class CountingTransport: P2PDataChannelTransport, @unchecked Sendable {
        let events: AsyncStream<P2PTransportEvent>
        private let continuation: AsyncStream<P2PTransportEvent>.Continuation
        private let base: any P2PDataChannelTransport
        private let lock = NSLock()
        private var pump: Task<Void, Never>?
        private var counters = Counters()

        init(base: any P2PDataChannelTransport) {
            self.base = base
            var cont: AsyncStream<P2PTransportEvent>.Continuation!
            self.events = AsyncStream { cont = $0 }
            self.continuation = cont
            self.pump = Task { [weak self] in
                for await event in base.events {
                    guard let self else { break }
                    if case .dataChannelMessage(let data) = event {
                        self.recordIncoming(data)
                    }
                    self.continuation.yield(event)
                }
                self?.continuation.finish()
            }
        }

        private func recordIncoming(_ data: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = obj?["type"] as? String
            let hasDelta = obj?["zone_delta"] != nil
            lock.lock()
            counters.bytesIn += data.count
            if type == "SPACE_CATALOG_SNAPSHOT" {
                counters.snapshotPages += 1
            } else if type == "SPACE_CATALOG_CHANGED" {
                counters.catalogChanges += 1
                if hasDelta { counters.zoneDeltas += 1 }
            }
            lock.unlock()
        }

        private func recordOutgoing(_ data: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = obj?["type"] as? String
            lock.lock()
            counters.bytesOut += data.count
            if type == "SPACE_SYNC_REQUEST" { counters.syncRequests += 1 }
            lock.unlock()
        }

        func snapshot() -> Counters {
            lock.lock()
            defer { lock.unlock() }
            return counters
        }

        func diff(since prev: Counters) -> Counters {
            let now = snapshot()
            return Counters(
                syncRequests: now.syncRequests - prev.syncRequests,
                snapshotPages: now.snapshotPages - prev.snapshotPages,
                catalogChanges: now.catalogChanges - prev.catalogChanges,
                zoneDeltas: now.zoneDeltas - prev.zoneDeltas,
                bytesIn: now.bytesIn - prev.bytesIn,
                bytesOut: now.bytesOut - prev.bytesOut
            )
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
        func close() { pump?.cancel(); base.close() }
        func send(_ data: Data) throws {
            recordOutgoing(data)
            try base.send(data)
        }
    }

    // Opt-in only. Preserve the catalog-only baseline without negotiating a
    // side channel when comparing with earlier versions of this benchmark.
    final class CursorTransport: CountingTransport, SpaceCursorTransport, @unchecked Sendable {
        private let cursor: any SpaceCursorTransport
        private let meterLock = NSLock()
        private var tx = 0, rx = 0, sent = 0, received = 0
        private var relay: Task<Void, Never>?
        private let pipe = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        var cursorMessages: AsyncStream<Data> { pipe.stream }
        var cursorOpen: Bool { cursor.cursorOpen }
        var stats: (tx: Int, rx: Int, sent: Int, received: Int) {
            meterLock.withLock { (tx, rx, sent, received) }
        }

        init(cursor: any SpaceCursorTransport) {
            self.cursor = cursor
            super.init(base: cursor)
            relay = Task { [weak self] in
                for await data in cursor.cursorMessages {
                    guard let self else { break }
                    meterLock.withLock { rx += data.count; received += 1 }
                    pipe.continuation.yield(data)
                }
                self?.pipe.continuation.finish()
            }
        }
        func enableCursorChannel(initiator: Bool) throws {
            try cursor.enableCursorChannel(initiator: initiator)
        }
        func sendCursor(_ data: Data) -> Bool {
            guard cursor.sendCursor(data) else { return false }
            meterLock.withLock { tx += data.count; sent += 1 }
            return true
        }
        override func close() {
            relay?.cancel()
            pipe.continuation.finish()
            super.close()
        }
    }

    /// Use a unique x coordinate per input to correlate actual B-side events
    /// with A-side input timestamps. No clock or benchmark fields on the wire.
    final class CursorSamples: @unchecked Sendable {
        private let lock = NSLock()
        private var started: [Double: UInt64] = [:]
        private var delays: [Double] = []
        private var first: UInt64 = 0
        private var last: UInt64 = 0
        private var inputs = 0

        func receive(_ point: SpaceCursor.Point?) {
            let now = DispatchTime.now().uptimeNanoseconds
            guard let point else { return }
            lock.withLock {
                if let t = started.removeValue(forKey: point.x) {
                    delays.append(Double(now - t) / 1_000_000)
                }
            }
        }

        func publish(_ guest: SharedSpaceGuestSession, offset: Int, limit: Int) async {
            for i in 1...limit {
                if Task.isCancelled { return }
                let x = Double(offset + i)
                lock.withLock {
                    last = DispatchTime.now().uptimeNanoseconds
                    if inputs == 0 { first = last }
                    started[x] = last
                    inputs += 1
                }
                _ = await guest.publishCursor(.init(x: x, y: 50))
                do { try await Task.sleep(for: .milliseconds(55)) } catch { return }
            }
        }

        func report() -> [String: Any] {
            lock.withLock {
                let values = delays.sorted()
                precondition(!values.isEmpty, "No cursor events reached B")
                return [
                    "inputs": inputs, "delivered": values.count, "missing": inputs - values.count,
                    "input_hz": Double(inputs - 1) * 1e9 / Double(max(1, last - first)),
                    "p50_ms": values[(values.count - 1) / 2],
                    "p95_ms": values[(values.count * 95 - 1) / 100],
                    "max_ms": values.last!
                ]
            }
        }
    }

    actor SnapshotTracker {
        var latest: SharedSpaceGuestSession.Snapshot?
        var transport: CountingTransport?
        var waiters: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, Never>)] = []

        func setTransport(_ t: CountingTransport) { transport = t }
        func getTransport() -> CountingTransport? { transport }

        func update(_ snap: SharedSpaceGuestSession.Snapshot) {
            latest = snap
            var keep: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, Never>)] = []
            for (target, cont) in waiters {
                if snap.revision >= target { cont.resume(returning: snap) }
                else { keep.append((target, cont)) }
            }
            waiters = keep
        }

        func wait(forRevision target: UInt64) async -> SharedSpaceGuestSession.Snapshot {
            if let latest, latest.revision >= target { return latest }
            return await withCheckedContinuation { cont in
                waiters.append((target, cont))
            }
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        return s[s.count / 2]
    }

    @MainActor static func main() async throws {
        let measureCursors = CommandLine.arguments.last == "--cursors"
        guard CommandLine.arguments.count == (measureCursors ? 4 : 3),
              let port = Int(CommandLine.arguments[1]),
              let totalCards = Int(CommandLine.arguments[2]),
              totalCards >= 100, totalCards % 100 == 0 else {
            fputs("Usage: BenchZoneDelta <port> <cards_multiple_of_100> [--cursors]\n", stderr)
            exit(2)
        }
        let zoneCount = totalCards / 100
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dd-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let keys = InMemorySharedSpaceKeyStore()
        let manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: keys)
        let host = try await manager.createHostedSpace(
            title: "Bench \(totalCards)", organizerName: "Host", temporary: true,
            origin: URL(string: "http://127.0.0.1:\(port)")!
        )
        let sid = manager.selectedSpaceId!
        let store = try SharedSpaceStore(directoryURL: root)
        let identity = try SharedSpaceDeviceIdentity.loadOrCreate(using: keys)

        // Seed zones (100 cards per zone) directly in store.
        var doc = try store.loadSpaceDocument(spaceId: sid)!.migratedToCanvas()
        let baseNow = Int64(Date().timeIntervalSince1970 * 1000)
        for z in 0..<zoneCount {
            let zId = "zone-\(z)"
            doc.canvas!.zones.append(SpaceCanvasZone(
                zoneId: zId, title: "Zone \(z)", authorDeviceId: identity.deviceId,
                revision: 1,
                boardPosition: SpaceBoardPosition(
                    x: Double((z % 10) * 1800), y: Double((z / 10) * 1400),
                    width: 1600, height: 1200, zIndex: z
                )
            ))
            for i in 0..<100 {
                doc.items.append(SpaceItem(
                    itemId: "z\(z)-c\(i)", spaceId: sid, kind: .note,
                    authorDeviceId: identity.deviceId,
                    title: "Card \(z)-\(i)",
                    boardPosition: SpaceBoardPosition(
                        x: 16.0 + Double(i % 10) * 140.0,
                        y: 24.0 + Double(i / 10) * 100.0,
                        width: 120, height: 80, zIndex: i
                    ),
                    zoneId: zId,
                    revision: 1, createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false
                ))
            }
        }
        doc.space.catalogRevision += 1
        try store.saveSpaceDocument(doc)
        manager.reloadFromStore()
        await host.setManualApproval(false)
        let (invite, pin) = await host.invitation()

        let trackerA = SnapshotTracker()
        let trackerB = SnapshotTracker()
        let gA = try SharedSpaceGuestSession(link: invite, name: "BenchA", pin: pin)
        let gB = try SharedSpaceGuestSession(link: invite, name: "BenchB", pin: pin)
        #if DEBUG
        await gA.setDebugTransportWrapper { base in
            let w = measureCursors ? CursorTransport(cursor: base as! any SpaceCursorTransport) : CountingTransport(base: base)
            Task { await trackerA.setTransport(w) }
            return w
        }
        await gB.setDebugTransportWrapper { base in
            let w = measureCursors ? CursorTransport(cursor: base as! any SpaceCursorTransport) : CountingTransport(base: base)
            Task { await trackerB.setTransport(w) }
            return w
        }
        #endif

        let taskA = Task { try? await gA.runCatalog { ev in if case .snapshot(let s) = ev { await trackerA.update(s) } } }
        let taskB = Task { try? await gB.runCatalog { ev in if case .snapshot(let s) = ev { await trackerB.update(s) } } }
        defer { taskA.cancel(); taskB.cancel() }

        let initialRev = doc.space.catalogRevision
        let initA = await trackerA.wait(forRevision: initialRev)
        let initB = await trackerB.wait(forRevision: initialRev)
        try require(initA.items.count == totalCards && initB.items.count == totalCards)
        try require(initA.supportsZoneCommands && initB.supportsZoneCommands)

        // Separate host write cost & zoneMoveDelta build cost measurement (1 warmup + 5 repeats).
        let writer = SharedSpaceDeviceIdentity()
        let baseDocBeforeWrite = try store.loadSpaceDocument(spaceId: sid)!
        var writeMsSamples: [Double] = []
        var buildDeltaMsSamples: [Double] = []
        var lastDeltaBytes = 0
        var lastCmdBytes = 0
        let sampleTargets: [(Double, Double)] = [
            (100.25, -40.5), (-80.75, 120.25), (250.5, 90.75),
            (-15.25, -200.5), (320.0, 60.25), (0.0, 0.0),
        ]

        // Live WebRTC A -> Host -> B (1 warmup + 5 measured repeats).
        var e2eMsSamples: [Double] = []
        var bytesInA: [Int] = []
        var bytesInB: [Int] = []
        var bytesOutA: [Int] = []
        var expectedRev = initialRev
        let z0BaseLocals: [(String, Double, Double)] = doc.items
            .filter { $0.zoneId == "zone-0" }
            .map { ($0.itemId, $0.boardPosition!.x, $0.boardPosition!.y) }
        let untouchedItem = zoneCount > 1 ? doc.items.first { $0.zoneId == "zone-1" }! : nil

        var cursorResults: [String: Any] = [:]
        let concurrent = CursorSamples()
        var publisher: Task<Void, Never>?
        defer { publisher?.cancel() }
        if measureCursors {
            let a = await trackerA.getTransport() as! CursorTransport
            let b = await trackerB.getTransport() as! CursorTransport
            for _ in 0..<200 {
                if a.cursorOpen && b.cursorOpen { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            try require(a.cursorOpen && b.cursorOpen, "Cursor channel did not open")
            // Detect even a rewrite of identical JSON (including atomic replacement).
            func documentStamp() throws -> (UInt64, Date) {
                let file = root.appendingPathComponent("spaces/\(sid).json")
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                guard let inode = attrs[.systemFileNumber] as? NSNumber,
                      let modified = attrs[.modificationDate] as? Date else {
                    throw InvalidSample(line: #line, reason: "missing document attributes")
                }
                return (inode.uint64Value, modified)
            }
            let stamp = try documentStamp()
            let before = try store.loadSpaceDocument(spaceId: sid)!
            let preA = a.snapshot(), preB = b.snapshot()
            let idle = CursorSamples()
            await gB.setCursorHandler { _, f in idle.receive(f?.point) }
            await idle.publish(gA, offset: 0, limit: 40)
            try await Task.sleep(for: .milliseconds(250))
            let after = try store.loadSpaceDocument(spaceId: sid)!
            try require(stamp == documentStamp(), "Idle cursor activity rewrote the document")
            try require(before == after, "Idle cursor activity changed the document")
            for d in [a.diff(since: preA), b.diff(since: preB)] {
                try require(d.bytesIn == 0 && d.bytesOut == 0, "Cursor traffic leaked onto the catalog channel")
            }
            cursorResults["idle"] = idle.report()
            cursorResults["idle_a_bytes_out"] = a.stats.tx
            cursorResults["idle_b_bytes_in"] = b.stats.rx
            cursorResults["idle_a_sent"] = a.stats.sent
            cursorResults["idle_b_received"] = b.stats.received
            await gB.setCursorHandler { _, f in concurrent.receive(f?.point) }
            publisher = Task.detached { await concurrent.publish(gA, offset: 1000, limit: 2000) }
        }

        for run in 0..<6 {
            let (tx, ty) = sampleTargets[run]
            let preA = (await trackerA.getTransport())!.snapshot()
            let preB = (await trackerB.getTransport())!.snapshot()
            expectedRev += 1

            let t0 = DispatchTime.now().uptimeNanoseconds
            let outcome = try await gA.sendZoneCommand(
                .moveZone(zoneId: "zone-0", worldOrigin: SpaceCanvasPoint(x: tx, y: ty)),
                timeoutSeconds: 10, syncFallbackSeconds: 0.05
            )
            let snapB = await trackerB.wait(forRevision: expectedRev)
            let t1 = DispatchTime.now().uptimeNanoseconds

            try require(outcome.status == "applied" && outcome.synced && outcome.revision == expectedRev)
            lastCmdBytes = outcome.prepared.frame.count

            // Wait past the 50 ms ACK fallback timer to verify zero delayed sync requests.
            try await Task.sleep(for: .milliseconds(110))
            let dA = (await trackerA.getTransport())!.diff(since: preA)
            let dB = (await trackerB.getTransport())!.diff(since: preB)
            try require(dA.syncRequests == 0 && dA.snapshotPages == 0 && dA.zoneDeltas == 1 && dA.catalogChanges == 1,
                         "A counters unexpected: \(dA)")
            try require(dB.syncRequests == 0 && dB.snapshotPages == 0 && dB.zoneDeltas == 1 && dB.catalogChanges == 1,
                         "B counters unexpected: \(dB)")

            // Exact coordinate verification on both A and B.
            let snapA = await trackerA.wait(forRevision: expectedRev)
            for snap in [snapA, snapB] {
                let z0 = snap.zones.first { $0.zoneId == "zone-0" }!
                try require(z0.boardX == tx && z0.boardY == ty)
                let map = Dictionary(uniqueKeysWithValues: snap.items.map { ($0.itemId, $0) })
                for (id, lx, ly) in z0BaseLocals {
                    let it = map[id]!
                    try require(it.boardX == tx + lx && it.boardY == ty + ly && it.itemRevision == "1")
                }
                if let u = untouchedItem {
                    let actual = map[u.itemId]!
                    try require(actual.boardX == 1800.0 + u.boardPosition!.x && actual.boardY == u.boardPosition!.y)
                }
            }

            if run > 0 {
                e2eMsSamples.append(Double(t1 - t0) / 1_000_000.0)
                bytesInA.append(dA.bytesIn)
                bytesInB.append(dB.bytesIn)
                bytesOutA.append(dA.bytesOut)
            }
        }

        if let publisher {
            publisher.cancel()
            await publisher.value
            try await Task.sleep(for: .milliseconds(500))
            await gB.setCursorHandler(nil)
            let a = await trackerA.getTransport() as! CursorTransport
            let b = await trackerB.getTransport() as! CursorTransport
            cursorResults["with_zone_writes"] = concurrent.report()
            cursorResults["writes_a_bytes_out"] = a.stats.tx - (cursorResults["idle_a_bytes_out"] as! Int)
            cursorResults["writes_b_bytes_in"] = b.stats.rx - (cursorResults["idle_b_bytes_in"] as! Int)
            cursorResults["writes_a_sent"] = a.stats.sent - (cursorResults["idle_a_sent"] as! Int)
            cursorResults["writes_b_received"] = b.stats.received - (cursorResults["idle_b_received"] as! Int)
        }

        // Measure pure local host write cost + zoneMoveDelta build cost on a fresh copy of the same board size.
        let writeRoot = root.appendingPathComponent("write-only")
        let writeStore = try SharedSpaceStore(directoryURL: writeRoot)
        let writeAccess = SharedSpaceAccessController(store: writeStore)
        var wDoc = baseDocBeforeWrite
        wDoc.members.append(SpaceDeviceMember(
            deviceId: writer.deviceId, publicKeyB64: writer.publicKeyB64, displayName: "Writer",
            role: .member, status: .approved, isTemporaryGuest: true,
            joinedAtMs: baseNow, lastSeenAtMs: baseNow, accessGeneration: wDoc.space.accessGeneration
        ))
        try writeStore.saveSpaceDocument(wDoc)
        var wZoneRev = wDoc.canvasZone("zone-0")!.revision
        for run in 0..<6 {
            let (tx, ty) = sampleTargets[run]
            let prev = try writeStore.loadSpaceDocument(spaceId: sid)!
            let prevRev = prev.space.catalogRevision
            let prevSeq = prev.opLog.last?.sequence ?? 0
            let op = try SharedSpaceSyncEngine.signZoneCommand(
                identity: writer,
                command: SpaceZoneCommand(
                    opId: "bench-w-\(run)", spaceId: sid,
                    accessGeneration: prev.space.accessGeneration,
                    createdAtMs: baseNow + Int64(run),
                    kind: .moveZone(zoneId: "zone-0", baseZoneRevision: wZoneRev, worldOrigin: .init(x: tx, y: ty))
                )
            )
            let tw0 = DispatchTime.now().uptimeNanoseconds
            let res = try writeAccess.applyGuestZoneCommand(
                spaceId: sid, organizerDeviceId: identity.deviceId,
                deviceId: writer.deviceId, publicKeyB64: writer.publicKeyB64,
                operation: op, nowMs: baseNow + Int64(run)
            )
            let tw1 = DispatchTime.now().uptimeNanoseconds
            guard case .applied = res else { preconditionFailure("bench write failed") }
            wZoneRev += 1
            let after = try writeStore.loadSpaceDocument(spaceId: sid)!
            let td0 = DispatchTime.now().uptimeNanoseconds
            let delta = SharedSpaceHostSession.zoneMoveDelta(
                document: after, baseRevision: prevRev, baseSequence: prevSeq, maxBytes: 65_536
            )!
            let td1 = DispatchTime.now().uptimeNanoseconds
            lastDeltaBytes = delta.count
            if run > 0 {
                writeMsSamples.append(Double(tw1 - tw0) / 1_000_000.0)
                buildDeltaMsSamples.append(Double(td1 - td0) / 1_000_000.0)
            }
        }

        // Peak RSS in MiB.
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let rssMiB = Double(ru.ru_maxrss) / (1024.0 * 1024.0)

        var out: [String: Any] = [
            "cards": totalCards,
            "zones": zoneCount,
            "e2e_median_ms": (median(e2eMsSamples) * 100).rounded() / 100,
            "e2e_min_ms": ((e2eMsSamples.min() ?? 0) * 100).rounded() / 100,
            "e2e_max_ms": ((e2eMsSamples.max() ?? 0) * 100).rounded() / 100,
            "write_median_ms": (median(writeMsSamples) * 100).rounded() / 100,
            "write_min_ms": ((writeMsSamples.min() ?? 0) * 100).rounded() / 100,
            "write_max_ms": ((writeMsSamples.max() ?? 0) * 100).rounded() / 100,
            "delta_build_median_ms": (median(buildDeltaMsSamples) * 1000).rounded() / 1000,
            "cmd_bytes": lastCmdBytes,
            "delta_frame_bytes": lastDeltaBytes,
            "a_bytes_in_median": Int(median(bytesInA.map(Double.init))),
            "a_bytes_out_median": Int(median(bytesOutA.map(Double.init))),
            "b_bytes_in_median": Int(median(bytesInB.map(Double.init))),
            "sync_requests_a": 0,
            "sync_requests_b": 0,
            "snapshot_pages_a": 0,
            "snapshot_pages_b": 0,
            "peak_rss_mib": (rssMiB * 100).rounded() / 100,
        ]
        if measureCursors { out["cursors"] = cursorResults }
        let json = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        await gA.stop()
        await gB.stop()
        await host.stop()
    }
}
