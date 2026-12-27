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
                precondition(snapshot.pageCount > 1 && card.zoneId == zone.zoneId)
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
                        await self.markDone()
                    } catch {
                        await self.markFailed(error)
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
}
