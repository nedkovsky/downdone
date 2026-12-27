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
        importCrypto: do {}
        let identity = SharedSpaceDeviceIdentity()
        var comps = URLComponents(url: invite.originURL, resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/ws/v1/spaces"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let ws = session.webSocketTask(with: comps.url!)
        ws.maximumMessageSize = 128 * 1024
        ws.resume()
        defer { ws.cancel(with: .goingAway, reason: nil) }
        func wsRecv() async throws -> [String: Any] {
            guard case .string(let text) = try await ws.receive(),
                  let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { throw Failure.invalidMessage }
            return obj
        }
        func wsSend(_ obj: [String: Any]) async throws {
            let data = try JSONSerialization.data(withJSONObject: obj)
            try await ws.send(.string(String(decoding: data, as: UTF8.self)))
        }
        let ch = try await wsRecv()
        let nonce = ch["nonce"] as! String
        let aad = "dd-space-pin-v1:\(invite.spaceId):\(invite.inviteId):\(nonce):\(identity.deviceId):\(identity.publicKeyB64)"
        let box = try AES.GCM.seal(Data(pin.utf8), using: SymmetricKey(data: invite.secretBytes), authenticating: Data(aad.utf8))
        try await wsSend(["type": "SPACE_JOIN", "spaceId": invite.spaceId, "inviteId": invite.inviteId,
                          "deviceId": identity.deviceId, "publicKeyB64": identity.publicKeyB64,
                          "displayName": "ZoneWriter", "isGuest": true,
                          "proof": P2PCrypto.base64UrlEncode(box.combined!)])
        actor WriterInbox {
            private var queue = [Data]()
            private var waiter: CheckedContinuation<Data, Never>?
            private var openedTransport: (any P2PDataChannelTransport)?
            private var openWaiter: CheckedContinuation<any P2PDataChannelTransport, Never>?
            func push(_ data: Data) {
                if let w = waiter { waiter = nil; w.resume(returning: data) }
                else { queue.append(data) }
            }
            func markOpen(_ tr: any P2PDataChannelTransport) {
                openedTransport = tr
                if let w = openWaiter { openWaiter = nil; w.resume(returning: tr) }
            }
            func waitOpen() async -> any P2PDataChannelTransport {
                if let tr = openedTransport { return tr }
                return await withCheckedContinuation { openWaiter = $0 }
            }
            func next() async -> Data {
                if !queue.isEmpty { return queue.removeFirst() }
                return await withCheckedContinuation { waiter = $0 }
            }
        }
        let inbox = WriterInbox()
        let wsPump = Task {
            var iceServers = [String]()
            var organizerId = ""
            var transport: (any P2PDataChannelTransport)?
            var readerTask: Task<Void, Never>?
            defer { readerTask?.cancel(); transport?.close() }
            while !Task.isCancelled {
                guard let msg = try? await wsRecv() else { break }
                let t = msg["type"] as? String
                if t == "SPACE_ADMITTED" {
                    organizerId = msg["organizerDeviceId"] as? String ?? ""
                    iceServers = (try? SharedSpaceGuestSession.stunServers(msg["iceServers"])) ?? []
                } else if t == "SPACE_OFFER", let sdp = msg["sdp"] as? String {
                    guard let tr = try? P2PDefaultTransport.makeSpaceTransport(iceServers: iceServers) else { break }
                    transport = tr
                    let org = organizerId
                    readerTask = Task {
                        for await ev in tr.events {
                            switch ev {
                            case .localDescription(let answer, let kind) where kind == "answer":
                                let sigText = "dd-space-answer-v1:\(invite.spaceId):\(nonce):\(identity.deviceId):\(answer)"
                                if let sig = try? identity.sign(data: Data(sigText.utf8)) {
                                    try? await wsSend(["type": "SPACE_ANSWER", "spaceId": invite.spaceId,
                                                       "toPeerId": org, "sdp": answer, "signature": sig])
                                }
                            case .localCandidate(let cand, let mid):
                                try? await wsSend(["type": "SPACE_ICE_CANDIDATE", "spaceId": invite.spaceId,
                                                   "toPeerId": org, "candidate": cand, "sdpMid": mid ?? "0"])
                            case .dataChannelOpen:
                                await inbox.markOpen(tr)
                            case .dataChannelMessage(let data):
                                await inbox.push(data)
                            default: break
                            }
                        }
                    }
                    try? tr.setRemoteDescription(sdp: sdp, type: "offer")
                } else if t == "SPACE_ICE_CANDIDATE", let c = msg["candidate"] as? String {
                    try? transport?.addRemoteCandidate(candidate: c, sdpMid: msg["sdpMid"] as? String)
                }
            }
        }
        defer { wsPump.cancel() }
        let tr = await inbox.waitOpen()
        func nextMsg() async throws -> [String: Any] {
            let data = await inbox.next()
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        func fetchV2() async throws -> (rev: UInt64, gen: UInt64, zones: [[String: Any]], items: [[String: Any]]) {
            try tr.send(Data(#"{"type":"SPACE_SYNC_REQUEST","catalog_version":2}"#.utf8))
            var zones = [[String: Any]](), items = [[String: Any]]()
            var rev: UInt64 = 0, gen: UInt64 = 0
            while true {
                let page = try await nextMsg()
                if page["type"] as? String == "SPACE_CATALOG_CHANGED" { continue }
                precondition(page["type"] as? String == "SPACE_CATALOG_SNAPSHOT")
                precondition(page["zone_commands_version"] as? Int == 1)
                rev = UInt64(page["revision"] as! String)!
                gen = UInt64(page["access_generation"] as! String)!
                zones.append(contentsOf: page["zones"] as! [[String: Any]])
                items.append(contentsOf: page["items"] as! [[String: Any]])
                if let next = page["next"] as? Int {
                    let req: [String: Any] = ["type": "SPACE_SYNC_REQUEST", "catalog_version": 2,
                                              "revision": String(rev), "offset": next, "access_generation": String(gen)]
                    try tr.send(try JSONSerialization.data(withJSONObject: req))
                } else { break }
            }
            return (rev, gen, zones, items)
        }
        func sendCmd(_ kind: SpaceZoneCommandKind, opId: String? = nil, gen: UInt64) async throws -> (frame: Data, opId: String) {
            let id = opId ?? ("op-" + UUID().uuidString.lowercased())
            let op = try SharedSpaceSyncEngine.signZoneCommand(identity: identity, command: SpaceZoneCommand(
                opId: id, spaceId: invite.spaceId, accessGeneration: gen,
                createdAtMs: Int64(Date().timeIntervalSince1970 * 1000), kind: kind))
            let opJson = String(decoding: try JSONEncoder().encode(op), as: UTF8.self)
            let frame = try JSONSerialization.data(withJSONObject: ["type": "SPACE_ZONE_COMMAND", "operation": opJson])
            try tr.send(frame)
            return (frame, id)
        }
        func expectApplied(_ kind: SpaceZoneCommandKind, gen: UInt64) async throws -> Data {
            let (frame, id) = try await sendCmd(kind, gen: gen)
            let first = try await nextMsg()
            let second = try await nextMsg()
            precondition(first["type"] as? String == "SPACE_ZONE_RESULT" && first["id"] as? String == id
                         && first["status"] as? String == "applied" && first["revision"] as? String != nil)
            precondition(second["type"] as? String == "SPACE_CATALOG_CHANGED"
                         && second["replacement"] == nil
                         && second["revision"] as? String == first["revision"] as? String)
            return frame
        }

        let snap0 = try await fetchV2()
        let note0 = snap0.items.first { ($0["title"] as? String) == "ZoneNote 0" }!
        let noteId = note0["item_id"] as! String
        let noteRev = UInt64(note0["item_revision"] as! String)!
        let gen = snap0.gen

        _ = try await expectApplied(.createZone(zoneId: "z-rtc-a", title: "Alpha",
            boardPosition: .init(x: 10, y: 20, width: 400, height: 300, zIndex: 0)), gen: gen)
        _ = try await expectApplied(.createZone(zoneId: "z-rtc-b", title: "Beta",
            boardPosition: .init(x: 500, y: 20, width: 400, height: 300, zIndex: 1)), gen: gen)
        let renameFrame = try await expectApplied(.renameZone(zoneId: "z-rtc-a", baseZoneRevision: 1, title: "Alpha 2"), gen: gen)
        // Duplicate replay must return duplicate + revision with no extra change.
        try tr.send(renameFrame)
        let dup = try await nextMsg()
        precondition(dup["type"] as? String == "SPACE_ZONE_RESULT" && dup["status"] as? String == "duplicate"
                     && dup["revision"] as? String != nil)
        // Foreign rename_zone on org-zone must be denied without revision.
        _ = try await sendCmd(.renameZone(zoneId: "org-zone", baseZoneRevision: 1, title: "Hijack"), gen: gen)
        let denied = try await nextMsg()
        precondition(denied["type"] as? String == "SPACE_ZONE_RESULT" && denied["status"] as? String == "denied"
                     && denied["revision"] == nil)
        _ = try await expectApplied(.moveZone(zoneId: "z-rtc-a", baseZoneRevision: 2,
            worldOrigin: .init(x: -100.25, y: 40.5)), gen: gen)
        _ = try await expectApplied(.putItemInZone(itemId: noteId, baseItemRevision: noteRev,
            targetZoneId: "z-rtc-a", baseTargetZoneRevision: 3, targetWorldOrigin: nil), gen: gen)
        _ = try await expectApplied(.moveCanvasItem(itemId: noteId, baseItemRevision: noteRev + 1,
            expectedZoneId: "z-rtc-a", baseZoneRevision: 4, targetWorldOrigin: .init(x: 60.5, y: 70.25)), gen: gen)
        _ = try await expectApplied(.transferItemZone(itemId: noteId, baseItemRevision: noteRev + 2,
            sourceZoneId: "z-rtc-a", baseSourceZoneRevision: 5,
            targetZoneId: "z-rtc-b", baseTargetZoneRevision: 1, targetWorldOrigin: nil), gen: gen)
        _ = try await expectApplied(.extractItemFromZone(itemId: noteId, baseItemRevision: noteRev + 3,
            sourceZoneId: "z-rtc-b", baseSourceZoneRevision: 2, targetWorldOrigin: nil), gen: gen)
        _ = try await expectApplied(.moveCanvasItem(itemId: noteId, baseItemRevision: noteRev + 4,
            expectedZoneId: nil, baseZoneRevision: nil, targetWorldOrigin: .init(x: 12.25, y: -5.5)), gen: gen)
        _ = try await expectApplied(.dissolveZone(zoneId: "z-rtc-a", baseZoneRevision: 6), gen: gen)
        print("PASS live WebRTC writer executed all 8 zone commands, duplicate replay, and foreign rename denial")
    }
}
