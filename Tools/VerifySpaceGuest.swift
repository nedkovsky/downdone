import Foundation

@main
struct VerifySpaceGuest {
    enum Failure: Error { case invalidInput, rejected, timeout, invalidSnapshot }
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
        guard let line = readLine() else { throw Failure.invalidInput }
        let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
        let invite = try SharedSpaceInviteLink.parse(input.url)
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
}
