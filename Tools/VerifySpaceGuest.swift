import CryptoKit
import Foundation

@main
struct VerifySpaceGuest {
    enum Failure: Error { case invalidInput, rejected, timeout, invalidSnapshot, invalidMessage }
    struct Input: Decodable { let url: String; let pin: String }
    private actor Progress {
        var complete = false
        let firstVisit = CommandLine.arguments.contains("--first-visit")
        var zoneRevision: UInt64?
        var receivedRevision: UInt64?
        var original: SharedSpaceGuestSession.CatalogItem?
        var moveApplied = false
        var checking = false
        var pending = false
        var admitted = false
        var offer = false
        var ice = false

        func catalog(_ event: SharedSpaceGuestSession.CatalogEvent, guest: SharedSpaceGuestSession) async {
            if case .moveResult(_, let status) = event {
                if status == "applied" { moveApplied = true; return }
                precondition(moveApplied && status == "conflict")
                print("PASS stale move rejected")
                complete = true
                await guest.stop()
                return
            }
            guard case .snapshot(let snapshot) = event else { return }
            precondition(snapshot.items.count == 12 && snapshot.accessGeneration != nil)
            let card = snapshot.items[1]
            if let zone = snapshot.zones.first {
                precondition(snapshot.zones.count == 1 && zone.zoneId == "group" && zone.title == "Монтаж")
                precondition((firstVisit && zoneRevision != nil ? snapshot.pageCount == 0 : snapshot.pageCount > 1) && card.zoneId == zone.zoneId)
                precondition(zone.boardWidth == 320 && zone.boardHeight == 190 && zone.boardZIndex == 3)
                if firstVisit && zoneRevision == nil {
                    precondition(zone.revision == "2" && zone.boardX == 280 && zone.boardY == -62)
                    precondition(card.boardX == 300 && card.boardY == -42)
                    zoneRevision = snapshot.revision
                    FileHandle.standardOutput.write(Data("MOVE-ZONE\n".utf8))
                    return
                }
                precondition(zone.revision == "3" && zone.boardX == -80.25 && zone.boardY == 55.5)
                precondition(card.boardX == -60.25 && card.boardY == 75.5)
                if firstVisit {
                    precondition(snapshot.revision > zoneRevision!)
                    print("PASS zone moved live with world coordinates")
                    complete = true
                    await guest.stop()
                } else {
                    precondition(zoneRevision == nil)
                    zoneRevision = snapshot.revision
                    print("PASS fresh guest recovered moved zone")
                    FileHandle.standardOutput.write(Data("DISSOLVE\n".utf8))
                }
                return
            }
            precondition(!firstVisit && snapshot.revision > zoneRevision!)
            precondition(card.zoneId == nil && card.boardX == -60.25 && card.boardY == 75.5)
            if let original {
                let moved = snapshot.items[0]
                precondition(moveApplied && moved.authorDeviceId == original.authorDeviceId)
                precondition(moved.boardX == 123 && moved.boardY == 456 && moved.noteText == original.noteText)
                print("PASS guest moved host note, owner and text unchanged")
                try! await guest.move(original, x: 99, y: 88)
                return
            }
            precondition(snapshot.items.count == 12 && snapshot.title == "Loopback")
            precondition(receivedRevision == nil ? snapshot.pageCount > 1 : snapshot.pageCount == 0)
            for (index, item) in snapshot.items.enumerated() {
                precondition(item.title == "Note \(index)" && item.kind == .note)
                let edited = receivedRevision != nil && index == 0
                precondition(item.noteText == (edited ? "Updated while connected" : String(repeating: "Ж", count: 12500)))
                if index != 1 { precondition(item.boardX == Double(index * 300) && item.boardY == -42) }
            }
            guard let previous = receivedRevision else {
                print("PASS zone dissolved without losing or shifting card")
                receivedRevision = snapshot.revision
                FileHandle.standardOutput.write(Data("READY\n".utf8))
                return
            }
            precondition(snapshot.revision > previous)
            print("PASS live edit applied without reloading pages")
            print("PASS Swift guest: direct WebRTC channel, paginated snapshot, 12 notes and coordinates")
            original = snapshot.items[0]
            try! await guest.move(snapshot.items[0], x: 123, y: 456)
        }

        func signaling(_ event: SharedSpaceGuestSession.Event, guest: SharedSpaceGuestSession) async {
            do {
                switch event {
                case .checking: checking = true
                case .waitingForApproval: pending = true
                case .admitted(let auth):
                    precondition(checking && pending && auth.role == .viewer)
                    admitted = true
                case .offer(let sdp):
                    precondition(admitted)
                    try await guest.answer(sdp: sdp)
                    offer = true
                case .ice(let candidate, let mid, let index):
                    try await guest.sendIce(candidate: candidate, sdpMid: mid, sdpMLineIndex: index)
                    ice = true
                case .ended(let code):
                    complete = code == "SPACE_PAUSED" && offer && ice
                    if complete { print("PASS Swift guest: manual approval, viewer role, signed answer, ICE, pause") }
                }
            } catch { await guest.stop() }
        }
    }

    static func main() async throws {
        if CommandLine.arguments.contains("--gen-identity") {
            let ident = SharedSpaceDeviceIdentity()
            let rec = ident.toRecord()
            emitJSON([
                "deviceId": ident.deviceId,
                "publicKeyB64": ident.publicKeyB64,
                "privateKeyPkcs8B64": rec.privateKeyPkcs8B64,
            ])
            return
        }
        if CommandLine.arguments.contains("--two-writer") {
            try await runTwoWriter()
            return
        }
        let rtc = CommandLine.arguments.contains("--webrtc")
        let zoneReader = CommandLine.arguments.contains("--zone-reader")
        let zoneWriter = CommandLine.arguments.contains("--zone-writer")
        guard let line = readLine() else { throw Failure.invalidInput }
        let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
        let invite = try SharedSpaceInviteLink.parse(input.url)
        if zoneReader {
            try await runZoneReader(invite: invite, pin: input.pin)
            return
        }
        if zoneWriter {
            try await runZoneWriter(invite: invite, pin: input.pin)
            return
        }
        precondition((try? SharedSpaceGuestSession.stunServers([["urls": "turn:example.org"]])) == nil)
        precondition((try? SharedSpaceGuestSession(link: invite, name: "Guest", pin: "１２３４")) == nil)
        let guest = try SharedSpaceGuestSession(link: invite, name: "Guest", pin: input.pin)
        do { try await guest.answer(sdp: "v=0"); throw Failure.rejected }
        catch SharedSpaceGuestSession.Failure.notAdmitted {}
        let progress = Progress()
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            await guest.stop()
        }
        defer { deadline.cancel() }
        if rtc {
            try await guest.runCatalog { event in await progress.catalog(event, guest: guest) }
        } else {
            try await guest.run { event in await progress.signaling(event, guest: guest) }
        }
        guard await progress.complete else { throw Failure.rejected }
    }

    private static func runZoneReader(invite: SharedSpaceInviteLink, pin: String) async throws {
        actor State {
            var announced = false
            var done = false
            func handle(_ event: SharedSpaceGuestSession.CatalogEvent, guest: SharedSpaceGuestSession) async {
                guard case .snapshot(let snap) = event else { return }
                if !announced {
                    announced = true
                    FileHandle.standardOutput.write(Data("READER-READY\n".utf8))
                    return
                }
                if let card = snap.items.first(where: { $0.title == "ZoneNote 0" }),
                   card.zoneId == nil, card.boardX == 12.25, card.boardY == -5.5,
                   snap.zones.contains(where: { $0.zoneId == "z-rtc-b" }),
                   !snap.zones.contains(where: { $0.zoneId == "z-rtc-a" }) {
                    print("PASS live WebRTC reader synced zone commands")
                    done = true
                    await guest.stop()
                }
            }
        }
        let guest = try SharedSpaceGuestSession(link: invite, name: "ZoneReader", pin: pin)
        let state = State()
        let deadline = Task { try await Task.sleep(for: .seconds(15)); await guest.stop() }
        defer { deadline.cancel() }
        try await guest.runCatalog { event in await state.handle(event, guest: guest) }
        guard await state.done else { throw Failure.rejected }
    }

    private static func runZoneWriter(invite: SharedSpaceInviteLink, pin: String) async throws {
        actor WriterState {
            var started = false
            var done = false
            var failure: Error?
            var task: Task<Void, Never>?

            func onSnapshot(_ snap: SharedSpaceGuestSession.Snapshot, guest: SharedSpaceGuestSession) {
                guard !started else { return }
                started = true
                // Execute guest zone writes in a separate Task so runCatalog's read loop stays unblocked.
                task = Task {
                    do {
                        guard await guest.canSendZoneCommands() else {
                            throw Failure.rejected
                        }
                        guard let note0 = snap.items.first(where: { $0.title == "ZoneNote 0" }) else {
                            throw Failure.invalidSnapshot
                        }
                        let noteId = note0.itemId

                        let c1 = try await guest.sendZoneCommand(.createZone(
                            zoneId: "z-rtc-a", title: "Alpha",
                            boardPosition: .init(x: 10, y: 20, width: 400, height: 300, zIndex: 0)))
                        precondition(c1.status == "applied" && c1.revision != nil && c1.synced)

                        let c2 = try await guest.sendZoneCommand(.createZone(
                            zoneId: "z-rtc-b", title: "Beta",
                            boardPosition: .init(x: 500, y: 20, width: 400, height: 300, zIndex: 1)))
                        precondition(c2.status == "applied" && c2.revision != nil && c2.synced)

                        let rename = try await guest.sendZoneCommand(.renameZone(zoneId: "z-rtc-a", title: "Alpha 2"))
                        precondition(rename.status == "applied" && rename.revision != nil && rename.synced)

                        // Explicit duplicate retry with exact saved bytes and id.
                        let dup = try await guest.retryZoneCommand(rename.prepared)
                        precondition(dup.status == "duplicate" && dup.revision == rename.revision && dup.synced)

                        // Foreign rename_zone on org-zone must be denied without revision.
                        let denied = try await guest.sendZoneCommand(.renameZone(zoneId: "org-zone", title: "Hijack"))
                        precondition(denied.status == "denied" && denied.revision == nil && denied.synced)

                        let mvZone = try await guest.sendZoneCommand(.moveZone(
                            zoneId: "z-rtc-a", worldOrigin: .init(x: -100.25, y: 40.5)))
                        precondition(mvZone.status == "applied" && mvZone.revision != nil && mvZone.synced)

                        let put = try await guest.sendZoneCommand(.putItemInZone(
                            itemId: noteId, targetZoneId: "z-rtc-a", targetWorldOrigin: nil))
                        precondition(put.status == "applied" && put.revision != nil && put.synced)

                        let mvInZone = try await guest.sendZoneCommand(.moveCanvasItem(
                            itemId: noteId, targetWorldOrigin: .init(x: 60.5, y: 70.25)))
                        precondition(mvInZone.status == "applied" && mvInZone.revision != nil && mvInZone.synced)

                        let transfer = try await guest.sendZoneCommand(.transferItemZone(
                            itemId: noteId, sourceZoneId: "z-rtc-a", targetZoneId: "z-rtc-b", targetWorldOrigin: nil))
                        precondition(transfer.status == "applied" && transfer.revision != nil && transfer.synced)

                        let extract = try await guest.sendZoneCommand(.extractItemFromZone(
                            itemId: noteId, sourceZoneId: "z-rtc-b", targetWorldOrigin: nil))
                        precondition(extract.status == "applied" && extract.revision != nil && extract.synced)

                        let mvOut = try await guest.sendZoneCommand(.moveCanvasItem(
                            itemId: noteId, targetWorldOrigin: .init(x: 12.25, y: -5.5)))
                        precondition(mvOut.status == "applied" && mvOut.revision != nil && mvOut.synced)

                        let dissolve = try await guest.sendZoneCommand(.dissolveZone(zoneId: "z-rtc-a"))
                        precondition(dissolve.status == "applied" && dissolve.revision != nil && dissolve.synced)

                        print("PASS live WebRTC writer executed all 8 zone commands, duplicate replay, and foreign rename denial")
                        self.markDone()
                    } catch {
                        self.markFailed(error)
                    }
                    await guest.stop()
                }
            }

            func markDone() { done = true }
            func markFailed(_ error: Error) { failure = error }
            func waitFinished() async { await task?.value }
        }

        let guest = try SharedSpaceGuestSession(link: invite, name: "ZoneWriter", pin: pin)
        let state = WriterState()
        let deadline = Task { try await Task.sleep(for: .seconds(15)); await guest.stop() }
        defer { deadline.cancel() }
        try await guest.runCatalog { event in
            if case .snapshot(let snap) = event {
                await state.onSnapshot(snap, guest: guest)
            }
        }
        await state.waitFinished()
        if let err = await state.failure { throw err }
        guard await state.done else { throw Failure.rejected }
    }

    private final class ControllableRTCTransport: SpaceCursorTransport, @unchecked Sendable {
        private var side: (any SpaceCursorTransport)? { base as? any SpaceCursorTransport }
        let cursorMessages: AsyncStream<Data>
        private let cursorContinuation: AsyncStream<Data>.Continuation
        private var cursorPumpTask: Task<Void, Never>?
        var cursorOpen: Bool { side?.cursorOpen == true }
        func enableCursorChannel(initiator: Bool) throws {
            guard let side else { throw Failure.invalidInput }
            try side.enableCursorChannel(initiator: initiator)
            startCursorPumpIfNeeded(side)
        }
        private func startCursorPumpIfNeeded(_ side: any SpaceCursorTransport) {
            let shouldStart = lock.withLock {
                if cursorPumpTask != nil { return false }
                return true
            }
            guard shouldStart else { return }
            let task = Task { [weak self] in
                for await data in side.cursorMessages {
                    guard let self else { break }
                    self.handleIncomingCursor(data)
                }
                self?.cursorContinuation.finish()
            }
            lock.withLock { cursorPumpTask = task }
        }
        private var reorderNextTwoIncoming = false
        private var heldIncomingPreview: Data?
        func armReorderNextTwoIncomingPreviews() {
            lock.withLock {
                reorderNextTwoIncoming = true
                heldIncomingPreview = nil
            }
        }
        private func handleIncomingCursor(_ data: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let isPreview = obj?["type"] as? String == "SPACE_DRAG_PREVIEW"
            var toDeliver: [Data] = []
            var reordered = false
            lock.withLock {
                if isPreview, reorderNextTwoIncoming {
                    if let held = heldIncomingPreview {
                        heldIncomingPreview = nil
                        reorderNextTwoIncoming = false
                        // Deliver newer second preview before older first preview.
                        toDeliver = [data, held]
                        reordered = true
                    } else {
                        heldIncomingPreview = data
                        return
                    }
                } else {
                    toDeliver = [data]
                }
            }
            for item in toDeliver { cursorContinuation.yield(item) }
            if reordered { VerifySpaceGuest.emitJSON(["event": "INCOMING-PREVIEW-REORDERED"]) }
        }
        private var dropNextPreview = false
        private var reorderNextTwoOutgoing = false
        private var heldOutgoingPreview: Data?
        func armDropPreview() { lock.withLock { dropNextPreview = true } }
        func armReorderNextTwoPreviews() {
            lock.withLock {
                reorderNextTwoOutgoing = true
                heldOutgoingPreview = nil
            }
        }
        func sendCursor(_ data: Data) -> Bool {
            if let frame = try? JSONDecoder().decode([String: String].self, from: data),
               frame["type"] == "SPACE_DRAG_PREVIEW" {
                let action: String = lock.withLock {
                    if dropNextPreview {
                        dropNextPreview = false
                        return "drop"
                    }
                    if reorderNextTwoOutgoing {
                        if heldOutgoingPreview != nil {
                            return "reorder-flush"
                        }
                        heldOutgoingPreview = data
                        return "reorder-hold"
                    }
                    return "send"
                }
                if action == "drop" {
                    VerifySpaceGuest.emitJSON(["event": "PREVIEW-DROPPED"])
                    return true
                }
                if action == "reorder-hold" {
                    return true
                }
                if action == "reorder-flush" {
                    let first = lock.withLock {
                        let h = heldOutgoingPreview
                        heldOutgoingPreview = nil
                        reorderNextTwoOutgoing = false
                        return h
                    }
                    let okNew = side?.sendCursor(data) == true
                    let okOld = first.map { side?.sendCursor($0) == true } ?? true
                    VerifySpaceGuest.emitJSON(["event": "PREVIEW-REORDERED"])
                    return okNew && okOld
                }
            }
            return side?.sendCursor(data) == true
        }

        let events: AsyncStream<P2PTransportEvent>
        private let continuation: AsyncStream<P2PTransportEvent>.Continuation
        private let base: any P2PDataChannelTransport
        private let lock = NSLock()
        private var pumpTask: Task<Void, Never>?
        private var holdingChanges = false
        private var heldChanges: [Data] = []
        private var dropAfterNextCommand = false
        private var droppingIncoming = false
        private var dropNextChange = false
        private var holdNextSend = false
        private var heldOutgoing: Data?
        private var syncRequests = 0
        private var snapshotPages = 0
        private var catalogChanges = 0
        private var zoneDeltas = 0
        private var catalogBytes = 0
        private var transferFrames = 0
        private var fileStatusFrames = 0
        private var fileStatusBytes = 0
        private var fileStatusLeaks = 0
        private static let forbiddenPublicKeys: Set<String> = [
            "local_path", "volume_identifier", "volume_name", "bookmark_b64",
            "binding_fingerprint", "owner_device_id", "role", "display_name",
            "check_session_id", "check_sequence", "checked_at_ms", "can_request_download",
            "secrets", "pin",
        ]
        var onCommandSent: (@Sendable () -> Void)?
        var onCommandHeld: (@Sendable () -> Void)?

        func snapshotStats() -> [String: Int] {
            lock.lock()
            defer { lock.unlock() }
            return [
                "syncRequests": syncRequests,
                "snapshotPages": snapshotPages,
                "catalogChanges": catalogChanges,
                "zoneDeltas": zoneDeltas,
                "catalogBytes": catalogBytes,
                "transferFrames": transferFrames,
                "fileStatusFrames": fileStatusFrames,
                "fileStatusBytes": fileStatusBytes,
                "fileStatusLeaks": fileStatusLeaks,
            ]
        }

        func armDropNextChange() {
            lock.lock()
            dropNextChange = true
            lock.unlock()
        }

        init(base: any P2PDataChannelTransport) {
            self.base = base
            var cont: AsyncStream<P2PTransportEvent>.Continuation!
            self.events = AsyncStream { cont = $0 }
            self.continuation = cont
            var cCont: AsyncStream<Data>.Continuation!
            self.cursorMessages = AsyncStream { cCont = $0 }
            self.cursorContinuation = cCont
            self.pumpTask = Task { [weak self] in
                for await event in base.events {
                    guard let self else { break }
                    self.handleIncoming(event)
                }
                self?.continuation.finish()
            }
        }

        private func handleIncoming(_ event: P2PTransportEvent) {
            if case .dataChannelMessage(let data) = event {
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let msgType = obj?["type"] as? String
                let action: String
                lock.lock()
                if msgType == "SPACE_CATALOG_SNAPSHOT" {
                    snapshotPages += 1
                    catalogBytes += data.count
                } else if msgType == "SPACE_CATALOG_CHANGED" {
                    catalogChanges += 1
                    catalogBytes += data.count
                    if obj?["zone_delta"] != nil { zoneDeltas += 1 }
                } else if let msgType, SpaceTransferControl.handles(msgType) {
                    transferFrames += 1
                } else if let msgType, SpaceFileStatus.isFileStatusMessageType(msgType) {
                    fileStatusFrames += 1
                    fileStatusBytes += data.count
                    if msgType == SpaceFileStatus.snapshotType || msgType == SpaceFileStatus.deltaType,
                       let obj {
                        for k in obj.keys where Self.forbiddenPublicKeys.contains(k) { fileStatusLeaks += 1 }
                        if let entries = obj["entries"] as? [[String: Any]] {
                            for entry in entries {
                                for k in entry.keys where Self.forbiddenPublicKeys.contains(k) { fileStatusLeaks += 1 }
                            }
                        }
                    }
                }
                if droppingIncoming {
                    action = "drop"
                } else if msgType == "SPACE_CATALOG_CHANGED", dropNextChange {
                    dropNextChange = false
                    action = "drop"
                } else if holdingChanges, msgType == "SPACE_CATALOG_CHANGED" {
                    heldChanges.append(data)
                    action = "hold"
                } else {
                    action = "forward"
                }
                lock.unlock()
                if action == "forward" {
                    continuation.yield(event)
                }
                return
            }
            continuation.yield(event)
        }

        func setHoldChanges(_ hold: Bool) {
            var toFlush: [Data] = []
            lock.lock()
            holdingChanges = hold
            if !hold {
                toFlush = heldChanges
                heldChanges.removeAll()
            }
            lock.unlock()
            for data in toFlush {
                continuation.yield(.dataChannelMessage(data))
            }
        }

        func armDropIncomingAfterSend() {
            lock.lock()
            dropAfterNextCommand = true
            lock.unlock()
        }

        func armHoldNextSend() {
            lock.lock()
            holdNextSend = true
            lock.unlock()
        }

        func releaseHeldSend() -> Bool {
            lock.lock()
            let held = heldOutgoing
            heldOutgoing = nil
            holdNextSend = false
            lock.unlock()
            guard let held, base.isOpen else { return false }
            return (try? base.send(held)) != nil
        }

        func forceClose() {
            lock.lock()
            heldOutgoing = nil
            holdNextSend = false
            lock.unlock()
            base.close()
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
        func close() {
            lock.lock()
            heldOutgoing = nil
            holdNextSend = false
            heldIncomingPreview = nil
            heldOutgoingPreview = nil
            let cTask = cursorPumpTask
            cursorPumpTask = nil
            lock.unlock()
            cTask?.cancel()
            cursorContinuation.finish()
            pumpTask?.cancel()
            base.close()
        }

        func send(_ data: Data) throws {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let msgType = obj?["type"] as? String
            lock.lock()
            if msgType == "SPACE_SYNC_REQUEST" {
                syncRequests += 1
            }
            let shouldHold = holdNextSend
            let shouldDrop = dropAfterNextCommand
            lock.unlock()
            if (shouldHold || shouldDrop), msgType == "SPACE_ZONE_COMMAND" {
                if shouldHold {
                    lock.lock()
                    holdNextSend = false
                    heldOutgoing = data
                    let cb = onCommandHeld
                    lock.unlock()
                    cb?()
                    return
                }
                try base.send(data)
                lock.lock()
                dropAfterNextCommand = false
                droppingIncoming = true
                let cb = onCommandSent
                lock.unlock()
                cb?()
                return
            }
            try base.send(data)
        }
    }

    private struct TwoWriterInit: Decodable {
        let url: String?
        let pin: String?
        let name: String?
        let legacyDrag: Bool?
        let legacyNoFileStatus: Bool?
        let legacyCatalogV1: Bool?
        let resumeOrigin: String?
        let spaceId: String?
        let identityRecord: StoredSpaceIdentityRecord?
        let bindings: [SpaceLocalFileBinding]?
    }

    private struct EncodedPrepared: Codable {
        let id: String
        let frameB64: String
        let spaceId: String
        let deviceId: String
        let publicKeyB64: String
        let accessGeneration: String
    }

    private static func emitJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    private static func runTwoWriter() async throws {
        actor State {
            var deviceId = ""
            var latest: SharedSpaceGuestSession.Snapshot?
            var announcedReady = false
            var lastPrepared: SharedSpaceGuestSession.PreparedZoneCommand?
            var waiters: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, Error>)] = []
            var wrapper: ControllableRTCTransport?
            var endedCode: String?
            var fileStatuses: [String: SpaceLiveFileStatus] = [:]
            var statusWaiters: [(String, String, String, String, CheckedContinuation<SpaceLiveFileStatus, Error>)] = []

            func applyFileStatusEvent(_ event: SpaceFileStatusEvent) {
                switch event {
                case .snapshot(let map, _, _):
                    fileStatuses = map
                    VerifySpaceGuest.emitJSON(["event": "FILE-STATUS-SNAPSHOT", "count": map.count])
                case .updated(let changed, let removedIds, _, _):
                    for s in changed {
                        fileStatuses[s.itemId] = s
                        VerifySpaceGuest.emitJSON([
                            "event": "FILE-STATUS",
                            "itemId": s.itemId,
                            "availability": s.effectiveAvailability.rawValue,
                            "verificationState": s.verificationState.rawValue,
                            "reason": s.reason.rawValue,
                            "isOriginalVerified": s.isOriginalVerified,
                            "canStartTransfer": s.canStartTransfer,
                        ])
                    }
                    for r in removedIds { fileStatuses.removeValue(forKey: r) }
                case .cleared(let reason):
                    fileStatuses.removeAll()
                    VerifySpaceGuest.emitJSON(["event": "FILE-STATUS-CLEARED", "reason": reason.rawValue])
                }
                var remaining: [(String, String, String, String, CheckedContinuation<SpaceLiveFileStatus, Error>)] = []
                for w in statusWaiters {
                    if let s = fileStatuses[w.0],
                       s.effectiveAvailability.rawValue == w.1,
                       s.verificationState.rawValue == w.2,
                       s.reason.rawValue == w.3 {
                        w.4.resume(returning: s)
                    } else {
                        remaining.append(w)
                    }
                }
                statusWaiters = remaining
            }

            func waitForFileStatus(itemId: String, availability: String, state: String, reason: String) async throws -> SpaceLiveFileStatus {
                if let s = fileStatuses[itemId],
                   s.effectiveAvailability.rawValue == availability,
                   s.verificationState.rawValue == state,
                   s.reason.rawValue == reason {
                    return s
                }
                if endedCode != nil { throw Failure.rejected }
                return try await withCheckedThrowingContinuation { cont in
                    statusWaiters.append((itemId, availability, state, reason, cont))
                }
            }

            func allFileStatusesJson() -> String {
                var rows: [String: [String: Any]] = [:]
                for (k, s) in fileStatuses {
                    var row: [String: Any] = [
                        "availability": s.effectiveAvailability.rawValue,
                        "verificationState": s.verificationState.rawValue,
                        "reason": s.reason.rawValue,
                        "isOriginalVerified": s.isOriginalVerified,
                        "canStartTransfer": s.canStartTransfer,
                    ]
                    if let fh = s.failedHealth { row["failedHealth"] = fh.rawValue }
                    rows[k] = row
                }
                let data = (try? JSONSerialization.data(withJSONObject: rows)) ?? Data("{}".utf8)
                return String(decoding: data, as: UTF8.self)
            }

            var publicKeyHash = ""
            func setDeviceId(_ id: String, key: String) {
                deviceId = id
                publicKeyHash = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            }
            func setWrapper(_ w: ControllableRTCTransport) { wrapper = w }
            func getWrapper() -> ControllableRTCTransport? { wrapper }
            func looseNote() throws -> SharedSpaceGuestSession.CatalogItem {
                guard let item = latest?.items.first(where: { $0.title == "LooseNote" }) else {
                    throw Failure.invalidInput
                }
                return item
            }
            func item(id: String) throws -> SharedSpaceGuestSession.CatalogItem {
                guard let item = latest?.items.first(where: { $0.itemId == id }) else {
                    throw Failure.invalidInput
                }
                return item
            }
            func zone(id: String) throws -> SharedSpaceGuestSession.CatalogZone {
                guard let zone = latest?.zones.first(where: { $0.zoneId == id }) else {
                    throw Failure.invalidInput
                }
                return zone
            }
            func bulkItemIds(zoneId: String) -> [String] {
                latest?.items.filter { $0.zoneId == zoneId }.map(\.itemId) ?? []
            }
            func setLastPrepared(_ p: SharedSpaceGuestSession.PreparedZoneCommand) { lastPrepared = p }
            func getLastPrepared() -> SharedSpaceGuestSession.PreparedZoneCommand? { lastPrepared }

            func onSnapshot(_ snap: SharedSpaceGuestSession.Snapshot) {
                latest = snap
                let ready = !announcedReady
                if ready { announcedReady = true }
                var remaining: [(UInt64, CheckedContinuation<SharedSpaceGuestSession.Snapshot, Error>)] = []
                for (target, cont) in waiters {
                    if snap.revision >= target { cont.resume(returning: snap) }
                    else { remaining.append((target, cont)) }
                }
                waiters = remaining
                if ready {
                    VerifySpaceGuest.emitJSON(snapshotPayload(event: "READY", snap: snap, deviceId: deviceId))
                }
            }

            func onEnded(_ code: String) {
                endedCode = code
                for (_, cont) in waiters {
                    cont.resume(throwing: Failure.rejected)
                }
                waiters.removeAll()
                for w in statusWaiters {
                    w.4.resume(throwing: Failure.rejected)
                }
                statusWaiters.removeAll()
                VerifySpaceGuest.emitJSON(["event": "ENDED", "code": code, "deviceId": deviceId])
            }

            func currentState(canSend: Bool) -> Data {
                var obj: [String: Any]
                if let snap = latest {
                    obj = snapshotPayload(event: "STATE", snap: snap, deviceId: deviceId)
                } else {
                    obj = ["event": "STATE", "deviceId": deviceId, "hasSnapshot": false]
                }
                obj["canSend"] = canSend
                return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
            }

            func waitForRevision(_ rev: UInt64) async throws -> Data {
                if let snap = latest, snap.revision >= rev {
                    let obj = snapshotPayload(event: "SYNCED", snap: snap, deviceId: deviceId)
                    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
                }
                if endedCode != nil { throw Failure.rejected }
                let snap = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SharedSpaceGuestSession.Snapshot, Error>) in
                    waiters.append((rev, cont))
                }
                let obj = snapshotPayload(event: "SYNCED", snap: snap, deviceId: deviceId)
                return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
            }

            private func snapshotPayload(event: String, snap: SharedSpaceGuestSession.Snapshot, deviceId: String) -> [String: Any] {
                var obj: [String: Any] = [
                    "event": event,
                    "deviceId": deviceId,
                    "publicKeyHash": publicKeyHash,
                    "revision": String(snap.revision),
                    "supportsZoneCommands": snap.supportsZoneCommands,
                    "supportsZoneDrag": snap.supportsZoneDrag,
                    "supportsFileStatus": snap.supportsFileStatus,
                    "accessGeneration": snap.accessGeneration.map(String.init) ?? "",
                    "looseExists": snap.items.contains { $0.title == "LooseNote" },
                ]
                obj["fileAvailabilities"] = Dictionary(
                    uniqueKeysWithValues: snap.items.filter { $0.kind == .file }.map { ($0.itemId, $0.availability ?? "") }
                )
                obj["zones"] = snap.zones.map { z in
                    ["zone_id": z.zoneId, "title": z.title, "revision": z.revision, "x": z.boardX, "y": z.boardY] as [String: Any]
                }
                if let loose = snap.items.first(where: { $0.title == "LooseNote" }) {
                    obj["looseId"] = loose.itemId
                    obj["looseX"] = loose.boardX
                    obj["looseY"] = loose.boardY
                    obj["looseRev"] = loose.itemRevision
                    obj["looseAuthor"] = loose.authorDeviceId
                }
                if let zone = snap.zones.first(where: { $0.zoneId == "shared-zone" }) {
                    obj["zoneX"] = zone.boardX
                    obj["zoneY"] = zone.boardY
                    obj["zoneRev"] = zone.revision
                }
                if let child = snap.items.first(where: { $0.title == "ChildNote" }) {
                    // Catalog v2 already delivers item board_x / board_y in world coordinates.
                    obj["childId"] = child.itemId
                    obj["childX"] = child.boardX ?? 0
                    obj["childY"] = child.boardY ?? 0
                    obj["childRev"] = child.itemRevision ?? ""
                    obj["childZone"] = child.zoneId ?? ""
                    obj["childAuthor"] = child.authorDeviceId
                }
                if let child1 = snap.items.first(where: { $0.title == "ChildNote1" }) {
                    obj["child1Id"] = child1.itemId
                    obj["child1X"] = child1.boardX ?? 0
                    obj["child1Y"] = child1.boardY ?? 0
                    obj["child1Rev"] = child1.itemRevision ?? ""
                    obj["child1Zone"] = child1.zoneId ?? ""
                }
                if let child2 = snap.items.first(where: { $0.title == "ChildNote2" }) {
                    obj["child2Id"] = child2.itemId
                    obj["child2X"] = child2.boardX ?? 0
                    obj["child2Y"] = child2.boardY ?? 0
                    obj["child2Rev"] = child2.itemRevision ?? ""
                    obj["child2Zone"] = child2.zoneId ?? ""
                }
                return obj
            }
        }

        let state = State()
        var lineIterator = FileHandle.standardInput.bytes.lines.makeAsyncIterator()
        guard let initLine = try await lineIterator.next() else { throw Failure.invalidInput }
        let initData = try JSONDecoder().decode(TwoWriterInit.self, from: Data(initLine.utf8))
        let guest: SharedSpaceGuestSession
        if let originStr = initData.resumeOrigin,
           let originURL = URL(string: originStr),
           let spId = initData.spaceId,
           let rec = initData.identityRecord {
            let ident = try SharedSpaceDeviceIdentity(record: rec)
            guest = try SharedSpaceGuestSession(
                originURL: originURL,
                spaceId: spId,
                name: initData.name ?? "OwnerGuest",
                identity: ident
            )
        } else {
            guard let urlStr = initData.url, let pin = initData.pin else { throw Failure.invalidInput }
            let invite = try SharedSpaceInviteLink.parse(urlStr)
            let ident = try initData.identityRecord.map { try SharedSpaceDeviceIdentity(record: $0) } ?? SharedSpaceDeviceIdentity()
            guest = try SharedSpaceGuestSession(link: invite, name: initData.name ?? "TwoWriter", pin: pin, identity: ident)
        }
        if let bindings = initData.bindings {
            await guest.setLocalFileBindings(bindings)
        }
        await guest.setDirectReadyHandler { transferId in
            emitJSON(["event": "DIRECT-READY", "transferId": transferId])
        }
        await guest.setTransferHandler { frame in
            switch frame {
            case .grant(let grant, let peerKey):
                emitJSON([
                    "event": "TRANSFER-GRANT", "transferId": grant.transferId, "itemId": grant.itemId,
                    "owner": grant.ownerDeviceId, "requester": grant.requesterDeviceId,
                    "organizer": grant.organizerDeviceId, "contentVersion": grant.contentVersion,
                    "signatureHash": Data(SHA256.hash(data: Data(grant.signatureB64.utf8))).base64EncodedString(),
                    "peerKeyHash": Data(SHA256.hash(data: Data(peerKey.utf8))).base64EncodedString(),
                ])
            case .ended(let transferId, let reason):
                emitJSON(["event": "TRANSFER-END", "transferId": transferId, "reason": reason])
            default:
                break
            }
        }
        await guest.setFileStatusHandler { event in
            Task { await state.applyFileStatusEvent(event) }
        }

        #if DEBUG
        if initData.legacyDrag == true {
            await guest.setDebugForceLegacyDragSubscription(true)
        }
        if initData.legacyNoFileStatus == true {
            await guest.setDebugDisableFileStatusSubscription(true)
        }
        if initData.legacyCatalogV1 == true {
            await guest.setDebugForceCatalogV1(true)
        }
        await guest.setDragHandler { drag in
            var payload: [String: Any] = [
                "event": "DRAG", "status": drag.status,
                "targetKind": drag.targetKind, "targetId": drag.itemID,
                "itemId": drag.itemID, "peerId": drag.peerID, "token": drag.token,
            ]
            if let zoneID = drag.zoneID { payload["zoneId"] = zoneID }
            if let point = drag.point {
                payload["x"] = point.x
                payload["y"] = point.y
            }
            emitJSON(payload)
        }
        await guest.setCursorHandler { id, frame in
            if let point = frame?.point {
                emitJSON(["event": "CURSOR", "peerId": id, "x": point.x, "y": point.y,
                          "name": frame?.identity?.name ?? ""])
            } else {
                emitJSON(["event": "CURSOR", "peerId": id, "hide": true])
            }
        }
        await guest.setDebugTransportWrapper { base in
            let wrapped = ControllableRTCTransport(base: base)
            wrapped.onCommandSent = {
                emitJSON(["event": "CMD-SENT"])
            }
            wrapped.onCommandHeld = {
                VerifySpaceGuest.emitJSON(["event": "CMD-HELD"])
            }
            Task { await state.setWrapper(wrapped) }
            return wrapped
        }
        #endif

        let runTask = Task {
            do {
                try await guest.runCatalog { event in
                    switch event {
                    case .admitted(let admission):
                        await state.setDeviceId(admission.identity.deviceId, key: admission.identity.publicKeyB64)
                    case .snapshot(let snap):
                        await state.onSnapshot(snap)
                    case .moveResult(let id, let status):
                        emitJSON(["event": "MOVE-RESULT", "id": id, "status": status])
                    case .ended(let code):
                        await state.onEnded(code)
                    default:
                        break
                    }
                }
            } catch {
                await state.onEnded("ERROR")
            }
        }
        defer { runTask.cancel() }

        func encodePrepared(_ p: SharedSpaceGuestSession.PreparedZoneCommand) -> String {
            let dto = EncodedPrepared(
                id: p.id,
                frameB64: p.frame.base64EncodedString(),
                spaceId: p.spaceId,
                deviceId: p.deviceId,
                publicKeyB64: p.publicKeyB64,
                accessGeneration: String(p.accessGeneration)
            )
            return (try! JSONEncoder().encode(dto)).base64EncodedString()
        }

        func emitOutcome(_ out: SharedSpaceGuestSession.ZoneCommandOutcome) async {
            await state.setLastPrepared(out.prepared)
            var payload: [String: Any] = [
                "event": "RESULT",
                "id": out.id,
                "status": out.status,
                "synced": out.synced,
                "preparedB64": encodePrepared(out.prepared),
            ]
            if let rev = out.revision { payload["revision"] = String(rev) }
            emitJSON(payload)
        }

        var activeOpTask: Task<Void, Never>?
        while let cmd = try await lineIterator.next() {
            let parts = cmd.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let verb = parts.first else { continue }
            switch verb {
            case "drag-begin":
                let note = try await state.looseNote()
                try await guest.beginDrag(note)
            case "drag-begin-zone":
                guard parts.count == 2 else { throw Failure.invalidInput }
                let z = try await state.zone(id: parts[1])
                try await guest.beginZoneDrag(z)
            case "drag-begin-item":
                guard parts.count == 2 else { throw Failure.invalidInput }
                let it = try await state.item(id: parts[1])
                try await guest.beginDrag(it)
            case "drag-reorder-preview":
                await state.getWrapper()?.armReorderNextTwoPreviews()
                emitJSON(["event": "REORDER-ARMED"])
            case "drag-reorder-incoming-preview":
                await state.getWrapper()?.armReorderNextTwoIncomingPreviews()
                emitJSON(["event": "INCOMING-REORDER-ARMED"])
            case "drag-finish-zone":
                guard parts.count == 5 || parts.count == 6,
                      let x = Double(parts[3]), let y = Double(parts[4]) else { throw Failure.invalidInput }
                let baseZone = try await state.zone(id: parts[2])
                let overrideRev = parts.count == 6 ? parts[5] : baseZone.revision
                let zoneArg = SharedSpaceGuestSession.CatalogZone(
                    zoneId: baseZone.zoneId, title: baseZone.title, revision: overrideRev,
                    boardX: baseZone.boardX, boardY: baseZone.boardY,
                    boardWidth: baseZone.boardWidth, boardHeight: baseZone.boardHeight,
                    boardZIndex: baseZone.boardZIndex
                )
                let tok = parts[1]
                activeOpTask = Task {
                    do {
                        let out = try await guest.finishZoneDrag(
                            zoneArg, worldOrigin: .init(x: x, y: y), dragToken: tok,
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)])
                    }
                }
            case "drag-finish-item":
                guard parts.count >= 5, parts.count <= 8,
                      let x = Double(parts[3]), let y = Double(parts[4]) else { throw Failure.invalidInput }
                let baseItem = try await state.item(id: parts[2])
                let itemRev = parts.count >= 6 && parts[5] != "-" ? parts[5] : baseItem.itemRevision
                let zoneId = parts.count >= 7 && parts[6] != "-" ? parts[6] : baseItem.zoneId
                let itemArg = SharedSpaceGuestSession.CatalogItem(
                    itemId: baseItem.itemId, authorDeviceId: baseItem.authorDeviceId, title: baseItem.title,
                    kind: baseItem.kind, noteText: baseItem.noteText, linkUrl: baseItem.linkUrl,
                    ownerDisplayName: baseItem.ownerDisplayName, availability: baseItem.availability,
                    itemRevision: itemRev, accessGeneration: baseItem.accessGeneration,
                    zoneId: zoneId, deleted: baseItem.deleted, fileSizeBytes: baseItem.fileSizeBytes,
                    boardX: baseItem.boardX, boardY: baseItem.boardY,
                    boardWidth: baseItem.boardWidth, boardHeight: baseItem.boardHeight,
                    boardZIndex: baseItem.boardZIndex
                )
                var zoneArg: SharedSpaceGuestSession.CatalogZone?
                if let zid = zoneId, let baseZone = try? await state.zone(id: zid) {
                    let zRev = parts.count == 8 && parts[7] != "-" ? parts[7] : baseZone.revision
                    zoneArg = SharedSpaceGuestSession.CatalogZone(
                        zoneId: baseZone.zoneId, title: baseZone.title, revision: zRev,
                        boardX: baseZone.boardX, boardY: baseZone.boardY,
                        boardWidth: baseZone.boardWidth, boardHeight: baseZone.boardHeight,
                        boardZIndex: baseZone.boardZIndex
                    )
                }
                let tok = parts[1]
                activeOpTask = Task {
                    do {
                        let out = try await guest.finishItemDrag(
                            itemArg, zone: zoneArg, targetWorldOrigin: .init(x: x, y: y), dragToken: tok,
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)])
                    }
                }
            case "display-zone":
                guard parts.count == 2 else { throw Failure.invalidInput }
                if let p = await guest.displayPosition(forZone: parts[1]) {
                    emitJSON(["event": "DISPLAY-ZONE", "zoneId": parts[1], "x": p.x, "y": p.y])
                } else {
                    emitJSON(["event": "DISPLAY-ZONE", "zoneId": parts[1], "missing": true])
                }
            case "display-item":
                guard parts.count == 2 else { throw Failure.invalidInput }
                if let p = await guest.displayPosition(forItem: parts[1]) {
                    emitJSON(["event": "DISPLAY-ITEM", "itemId": parts[1], "x": p.x, "y": p.y])
                } else {
                    emitJSON(["event": "DISPLAY-ITEM", "itemId": parts[1], "missing": true])
                }
            case "display-bulk":
                guard parts.count == 2 else { throw Failure.invalidInput }
                let zp = await guest.displayPosition(forZone: parts[1])
                let ids = await state.bulkItemIds(zoneId: parts[1])
                var items: [[String: Any]] = []
                for cid in ids {
                    if let p = await guest.displayPosition(forItem: cid) {
                        items.append(["item_id": cid, "x": p.x, "y": p.y])
                    }
                }
                emitJSON(["event": "DISPLAY-BULK", "zoneId": parts[1],
                          "x": zp?.x ?? 0, "y": zp?.y ?? 0, "items": items])
            case "create-zone":
                guard parts.count == 5, let x = Double(parts[3]), let y = Double(parts[4]) else { continue }
                let zid = parts[1], title = parts[2]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .createZone(zoneId: zid, title: title, boardPosition: .init(x: x, y: y, width: 260, height: 180, zIndex: 20)),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "put-item":
                guard parts.count == 3 else { continue }
                let iid = parts[1], zid = parts[2]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .putItemInZone(itemId: iid, targetZoneId: zid, targetWorldOrigin: nil),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "extract-item":
                guard parts.count == 3 else { continue }
                let iid = parts[1], zid = parts[2]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .extractItemFromZone(itemId: iid, sourceZoneId: zid, targetWorldOrigin: nil),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "transfer-item":
                guard parts.count == 4 else { continue }
                let iid = parts[1], src = parts[2], dst = parts[3]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .transferItemZone(itemId: iid, sourceZoneId: src, targetZoneId: dst, targetWorldOrigin: nil),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "dissolve-zone":
                guard parts.count == 2 else { continue }
                let zid = parts[1]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .dissolveZone(zoneId: zid),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "move-zone-id":
                guard parts.count == 4, let x = Double(parts[2]), let y = Double(parts[3]) else { continue }
                let zid = parts[1]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .moveZone(zoneId: zid, worldOrigin: .init(x: x, y: y)),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch { emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)]) }
                }
            case "drag-preview", "drag-drop-preview":
                guard parts.count == 4, let x = Double(parts[2]), let y = Double(parts[3]) else {
                    throw Failure.invalidInput
                }
                if verb == "drag-drop-preview" { await state.getWrapper()?.armDropPreview() }
                let ok = await guest.previewDrag(token: parts[1], point: .init(x: x, y: y))
                emitJSON(["event": "PREVIEW-SENT", "ok": ok])
            case "drag-cancel":
                guard parts.count == 2 else { throw Failure.invalidInput }
                try await guest.cancelDrag(token: parts[1])
            case "drag-finish":
                guard parts.count == 4, let x = Double(parts[2]), let y = Double(parts[3]) else {
                    throw Failure.invalidInput
                }
                let note = try await state.looseNote()
                let token = parts[1] == "-" ? nil : parts[1]
                let id = try await guest.move(note, x: x, y: y, dragToken: token)
                emitJSON(["event": "MOVE-SENT", "id": id])
            case "cursor-ready":
                for _ in 0..<300 {
                    if await guest.canPublishCursor() { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                emitJSON(["event": "CURSOR-READY", "ok": await guest.canPublishCursor()])
            case "cursor":
                guard parts.count == 3, let x = Double(parts[1]), let y = Double(parts[2]) else { throw Failure.invalidInput }
                let ok = await guest.publishCursor(.init(x: x, y: y))
                emitJSON(["event": "CURSOR-SENT", "ok": ok])
            case "cursor-hide":
                emitJSON(["event": "CURSOR-SENT", "ok": await guest.publishCursor(nil)])
            case "hold-changes":
                let hold = parts.count > 1 && parts[1] == "on"
                await state.getWrapper()?.setHoldChanges(hold)
                emitJSON(["event": "HOLD", "on": hold])
            case "drop-incoming-after-send":
                await state.getWrapper()?.armDropIncomingAfterSend()
                emitJSON(["event": "DROP-ARMED"])
            case "hold-send":
                await state.getWrapper()?.armHoldNextSend()
                emitJSON(["event": "HOLD-SEND-ARMED"])
            case "release-send":
                let sent = await state.getWrapper()?.releaseHeldSend() ?? false
                emitJSON(["event": "CMD-RELEASED", "sent": sent])
            case "force-close":
                await state.getWrapper()?.forceClose()
                emitJSON(["event": "CLOSED"])
            case "move-zone":
                guard parts.count == 3, let x = Double(parts[1]), let y = Double(parts[2]) else { continue }
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .moveZone(zoneId: "shared-zone", worldOrigin: .init(x: x, y: y)),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)])
                    }
                }
            case "move-child":
                guard parts.count == 4, let x = Double(parts[2]), let y = Double(parts[3]) else { continue }
                let itemId = parts[1]
                activeOpTask = Task {
                    do {
                        let out = try await guest.sendZoneCommand(
                            .moveCanvasItem(itemId: itemId, targetWorldOrigin: .init(x: x, y: y)),
                            timeoutSeconds: 10, syncFallbackSeconds: 0.05
                        )
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RESULT-ERROR", "error": String(describing: error)])
                    }
                }
            case "retry-last":
                guard let saved = await state.getLastPrepared() else {
                    emitJSON(["event": "RETRY-REJECTED", "reason": "missing"])
                    continue
                }
                activeOpTask = Task {
                    do {
                        let out = try await guest.retryZoneCommand(saved, timeoutSeconds: 10, syncFallbackSeconds: 0.05)
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RETRY-REJECTED", "error": String(describing: error)])
                    }
                }
            case "retry-prepared":
                guard parts.count == 2,
                      let raw = Data(base64Encoded: parts[1]),
                      let dto = try? JSONDecoder().decode(EncodedPrepared.self, from: raw),
                      let frame = Data(base64Encoded: dto.frameB64),
                      let gen = UInt64(dto.accessGeneration) else {
                    emitJSON(["event": "RETRY-REJECTED", "reason": "decode"])
                    continue
                }
                let prepared = SharedSpaceGuestSession.PreparedZoneCommand(
                    id: dto.id, frame: frame, spaceId: dto.spaceId,
                    deviceId: dto.deviceId, publicKeyB64: dto.publicKeyB64, accessGeneration: gen
                )
                activeOpTask = Task {
                    do {
                        let out = try await guest.retryZoneCommand(prepared, timeoutSeconds: 10, syncFallbackSeconds: 0.05)
                        await emitOutcome(out)
                    } catch {
                        emitJSON(["event": "RETRY-REJECTED", "error": String(describing: error)])
                    }
                }
            case "drop-next-change":
                await state.getWrapper()?.armDropNextChange()
                emitJSON(["event": "DROP-CHANGE-ARMED"])
            case "stats":
                var payload: [String: Any] = ["event": "STATS"]
                if let stats = await state.getWrapper()?.snapshotStats() {
                    for (k, v) in stats { payload[k] = v }
                }
                emitJSON(payload)
            case "state":
                let canSend = await guest.canSendZoneCommands()
                let data = await state.currentState(canSend: canSend)
                FileHandle.standardOutput.write(data + Data([10]))
            case "wait-rev":
                guard parts.count == 2, let rev = UInt64(parts[1]) else { continue }
                do {
                    let data = try await state.waitForRevision(rev)
                    FileHandle.standardOutput.write(data + Data([10]))
                } catch {
                    emitJSON(["event": "SYNC-ERROR"])
                }
            case "can-send":
                emitJSON(["event": "CAN-SEND", "value": await guest.canSendZoneCommands()])
            case "download-file":
                struct DownloadInput: Decodable {
                    let label: String
                    let destination: String
                    let spaceId: String
                    let itemId: String
                    let version: String
                }
                let input = try JSONDecoder().decode(DownloadInput.self, from: Data(cmd.dropFirst("download-file ".count).utf8))
                let destination = URL(fileURLWithPath: input.destination)
                let partial = SpaceFileDownload.partialURL(
                    destination: destination, spaceId: input.spaceId, itemId: input.itemId, contentVersion: input.version
                )
                let transferId = await guest.downloadFile(itemId: input.itemId, destination: destination) { event in
                    switch event {
                    case .progress(let bytes, let total):
                        emitJSON(["event": "DOWNLOAD-PROGRESS", "label": input.label, "bytes": bytes, "total": total])
                    case .completed(let sha):
                        emitJSON(["event": "DOWNLOAD-COMPLETE", "label": input.label, "sha": sha])
                    case .failed:
                        emitJSON(["event": "DOWNLOAD-FAILED", "label": input.label])
                    case .interrupted:
                        emitJSON(["event": "DOWNLOAD-INTERRUPTED", "label": input.label])
                    }
                }
                emitJSON(["event": "DOWNLOAD-START", "label": input.label, "transferId": transferId ?? "",
                          "partial": partial.path])
            case "pause-download":
                guard parts.count == 2 else { throw Failure.invalidInput }
                await guest.pauseDownload(transferId: parts[1])
                emitJSON(["event": "DOWNLOAD-PAUSED", "transferId": parts[1]])
            case "request-transfer":
                guard parts.count == 2 else { continue }
                let transferId = await guest.requestTransfer(itemId: parts[1])
                emitJSON(["event": "TRANSFER-REQUEST", "transferId": transferId ?? ""])
            case "cancel-transfer":
                guard parts.count == 2 else { continue }
                await guest.cancelTransfer(transferId: parts[1])
                emitJSON(["event": "TRANSFER-CANCEL", "transferId": parts[1]])
            case "active-transfers":
                let ids = await guest.activeTransferGrants().map(\.transferId).sorted()
                let ready = await guest.readyTransferIds().sorted()
                emitJSON(["event": "TRANSFER-LIST", "ids": ids.joined(separator: ","),
                       "readyIds": ready.joined(separator: ",")])
            case "file-statuses":
                emitJSON([
                    "event": "FILE-STATUSES",
                    "statusesJson": await state.allFileStatusesJson(),
                ])
            case "wait-file-status":
                guard parts.count == 5 else { continue }
                do {
                    let s = try await state.waitForFileStatus(
                        itemId: parts[1], availability: parts[2], state: parts[3], reason: parts[4]
                    )
                    emitJSON([
                        "event": "FILE-STATUS-MATCHED",
                        "itemId": s.itemId,
                        "availability": s.effectiveAvailability.rawValue,
                        "verificationState": s.verificationState.rawValue,
                        "reason": s.reason.rawValue,
                        "isOriginalVerified": s.isOriginalVerified,
                        "canStartTransfer": s.canStartTransfer,
                    ])
                } catch {
                    emitJSON(["event": "FILE-STATUS-WAIT-ERROR"])
                }
            case "reverify":
                let ids: [String]? = parts.count > 1 ? Array(parts.dropFirst()) : nil
                await guest.reverifyOwnedFiles(itemIds: ids)
                emitJSON(["event": "REVERIFY-SENT"])
            case "relink":
                guard parts.count >= 6 else { continue }
                let itemId = parts[1]
                let path = parts[2]
                let volId = parts[3]
                let volName = parts[4]
                let contentVersion = parts[5]
                let url = URL(fileURLWithPath: path)
                let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let mtimeMs = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                let sha = try? SharedSpaceTransferEngine.sha256HexOfFile(at: url)
                let spId = initData.spaceId ?? ""
                let binding = SpaceLocalFileBinding(
                    itemId: itemId, spaceId: spId, localPath: path,
                    volumeIdentifier: volId, volumeName: volName,
                    expectedSizeBytes: size, expectedModifiedAtMs: mtimeMs,
                    verifiedContentVersion: contentVersion, verifiedSha256Hex: sha,
                    bookmarkB64: nil, readable: true, lastCheckedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                )
                await guest.relinkOrUpdateLocalBinding(binding)
                emitJSON(["event": "RELINK-SENT", "itemId": itemId])
            case "stop":
                await activeOpTask?.value
                await guest.stop()
                _ = await runTask.result
                return
            default:
                continue
            }
        }
        await activeOpTask?.value
        await guest.stop()
        _ = await runTask.result
    }
}
