import CryptoKit
import Foundation

@main
struct VerifySpaceHost {
    static func reply(_ values: [String: String]) throws {
        FileHandle.standardOutput.write(try JSONEncoder().encode(values) + Data([10]))
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = InMemorySharedSpaceKeyStore()
        var manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: keys)
        var host = try await manager.createHostedSpace(title: "Loopback", organizerName: "Host", temporary: true,
            origin: URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])")!)
        let id = manager.selectedSpaceId!
        let initial = manager.spaces.first!.space
        precondition(initial.expiresAtMs == initial.createdAtMs + 86_400_000)
        let store = try SharedSpaceStore(directoryURL: root)
        let sync = SharedSpaceSyncEngine(store: store, access: SharedSpaceAccessController(store: store))
        let identity = try SharedSpaceDeviceIdentity.loadOrCreate(using: keys)
        final class HostDragLog: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [[String: Any]] = []
            func append(_ event: SharedSpaceHostSession.DragEvent) {
                var row: [String: Any] = [
                    "status": event.status,
                    "targetKind": event.targetKind,
                    "targetId": event.itemID,
                    "peerId": event.peerID,
                    "token": event.token,
                ]
                if let zoneId = event.zoneID { row["zoneId"] = zoneId }
                if let point = event.point {
                    row["x"] = point.x
                    row["y"] = point.y
                }
                lock.withLock { events.append(row) }
            }
            func all() -> [[String: Any]] { lock.withLock { events } }
            func clear() { lock.withLock { events.removeAll() } }
        }
        let hostDragLog = HostDragLog()
        await host.setDragHandler { hostDragLog.append($0) }
        await host.setDirectReadyHandler { transferId in
            try? reply(["event": "DIRECT-READY", "transferId": transferId])
        }
        await host.setTransferHandler { frame in
            switch frame {
            case .grant(let grant, let peerKey):
                try? reply([
                    "event": "TRANSFER-GRANT", "transferId": grant.transferId, "itemId": grant.itemId,
                    "owner": grant.ownerDeviceId, "requester": grant.requesterDeviceId,
                    "organizer": grant.organizerDeviceId, "contentVersion": grant.contentVersion,
                    "signatureHash": Data(SHA256.hash(data: Data(grant.signatureB64.utf8))).base64EncodedString(),
                    "peerKeyHash": Data(SHA256.hash(data: Data(peerKey.utf8))).base64EncodedString(),
                ])
            case .ended(let transferId, let reason):
                try? reply(["event": "TRANSFER-END", "transferId": transferId, "reason": reason])
            default:
                break
            }
        }
        func apply(_ kind: SpaceZoneCommandKind) throws {
            let doc = try store.loadSpaceDocument(spaceId: id)!
            let command = SpaceZoneCommand(opId: "op-" + UUID().uuidString.lowercased(), spaceId: id,
                accessGeneration: doc.space.accessGeneration, createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                kind: kind)
            guard case .applied = try sync.applyZoneCommand(spaceId: id, actor: identity, command: command)
            else { preconditionFailure("Zone command failed") }
            manager.reloadFromStore()
        }
        for try await command in FileHandle.standardInput.bytes.lines {
            switch command {
            case "stop":
                await host.stop()
                return
            case "edit":
                let first = manager.spaces.first!.items.first!
                try manager.updateNote(spaceId: id, itemId: first.itemId, noteText: "Updated while connected")
            case "seed":
                for index in 0..<12 {
                    _ = try manager.createNote(spaceId: id, title: "Note \(index)",
                                               noteText: String(repeating: "Ж", count: 12500),
                                               boardPosition: SpaceBoardPosition(x: Double(index * 300), y: -42,
                                                                                width: 250, height: 130, zIndex: index))
                }
                let note = manager.spaces.first!.items[1]
                try apply(.createZone(zoneId: "group", title: "Монтаж", boardPosition:
                    SpaceBoardPosition(x: 280, y: -62, width: 320, height: 190, zIndex: 3)))
                try apply(.putItemInZone(itemId: note.itemId, baseItemRevision: note.revision,
                    targetZoneId: "group", baseTargetZoneRevision: 1, targetWorldOrigin: nil))
            case "move-zone":
                try apply(.moveZone(zoneId: "group", baseZoneRevision: 2,
                                    worldOrigin: SpaceCanvasPoint(x: -80.25, y: 55.5)))
            case "dissolve":
                try apply(.dissolveZone(zoneId: "group", baseZoneRevision: 3))
            case "seed-zone-rtc":
                for index in 0..<2 {
                    _ = try manager.createNote(spaceId: id, title: "ZoneNote \(index)",
                                               noteText: "Owner text \(index)",
                                               boardPosition: SpaceBoardPosition(x: Double(index * 260), y: 20,
                                                                                width: 220, height: 120, zIndex: index))
                }
                try apply(.createZone(zoneId: "org-zone", title: "Owner Zone", boardPosition:
                    SpaceBoardPosition(x: 600, y: 20, width: 320, height: 190, zIndex: 5)))
            case "assert-zone-rtc":
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                precondition(doc.canvasZone("z-rtc-a") == nil)
                precondition(doc.canvasZone("z-rtc-b") != nil)
                precondition(doc.canvasZone("org-zone")?.title == "Owner Zone")
                let card = doc.items.first { $0.title == "ZoneNote 0" }!
                precondition(card.zoneId == nil && card.authorDeviceId == identity.deviceId)
                let world = doc.worldPosition(for: card)!
                precondition(world.x == 12.25 && world.y == -5.5)
                try reply(["ok": "true"])
                continue
            case "cursor":
                let sent = await host.publishCursor(.init(x: 72.25, y: -99))
                try reply(["cursor": sent ? "sent" : "failed"])
                continue
            case "seed-zone-drag":
                try apply(.createZone(zoneId: "shared-zone", title: "Shared Zone", boardPosition:
                    SpaceBoardPosition(x: 100, y: 100, width: 420, height: 260, zIndex: 1)))
                try apply(.createZone(zoneId: "other-zone", title: "Other Zone", boardPosition:
                    SpaceBoardPosition(x: 600, y: 100, width: 320, height: 200, zIndex: 2)))
                let child1 = try manager.createNote(spaceId: id, title: "ChildNote1",
                                                    noteText: "Child 1",
                                                    boardPosition: SpaceBoardPosition(x: 120.5, y: 130.25,
                                                                                      width: 180, height: 90, zIndex: 3))
                let child2 = try manager.createNote(spaceId: id, title: "ChildNote2",
                                                    noteText: "Child 2",
                                                    boardPosition: SpaceBoardPosition(x: 320.25, y: 150.5,
                                                                                      width: 180, height: 90, zIndex: 4))
                try apply(.putItemInZone(itemId: child1.itemId, baseItemRevision: child1.revision,
                                         targetZoneId: "shared-zone", baseTargetZoneRevision: 1,
                                         targetWorldOrigin: nil))
                try apply(.putItemInZone(itemId: child2.itemId, baseItemRevision: child2.revision,
                                         targetZoneId: "shared-zone", baseTargetZoneRevision: 2,
                                         targetWorldOrigin: nil))
                _ = try manager.createNote(spaceId: id, title: "LooseNote",
                                           noteText: "Outside zone",
                                           boardPosition: SpaceBoardPosition(x: 500, y: 400,
                                                                             width: 200, height: 100, zIndex: 5))
                // Same-ID namespace pair: free card "same-id" and zone "same-id".
                var seedDoc = try store.loadSpaceDocument(spaceId: id)!.migratedToCanvas()
                let baseMs = Int64(Date().timeIntervalSince1970 * 1000)
                seedDoc.canvas!.zones.append(SpaceCanvasZone(
                    zoneId: "same-id", title: "SameIdZone", authorDeviceId: identity.deviceId, revision: 1,
                    boardPosition: SpaceBoardPosition(x: 980, y: 100, width: 240, height: 160, zIndex: 6)
                ))
                seedDoc.items.append(SpaceItem(
                    itemId: "same-id", spaceId: id, kind: .note, authorDeviceId: identity.deviceId,
                    title: "SameIdCard", noteText: "Same ID card",
                    boardPosition: SpaceBoardPosition(x: 980, y: 340, width: 180, height: 90, zIndex: 7),
                    zoneId: nil, revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false
                ))
                // Bulk zone with 100 children to confirm 1 op and 1 delta per guest.
                seedDoc.canvas!.zones.append(SpaceCanvasZone(
                    zoneId: "bulk-zone", title: "Bulk Zone", authorDeviceId: identity.deviceId, revision: 1,
                    boardPosition: SpaceBoardPosition(x: 0, y: 700, width: 1600, height: 1200, zIndex: 8)
                ))
                for i in 0..<100 {
                    seedDoc.items.append(SpaceItem(
                        itemId: "bulk-c\(i)", spaceId: id, kind: .note, authorDeviceId: identity.deviceId,
                        title: "Bulk \(i)", noteText: "B\(i)",
                        boardPosition: SpaceBoardPosition(x: 16.0 + Double(i % 10) * 140.0,
                                                          y: 24.0 + Double(i / 10) * 100.0,
                                                          width: 120, height: 80, zIndex: 10 + i),
                        zoneId: "bulk-zone", revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false
                    ))
                }
                seedDoc.space.catalogRevision += 1
                try store.saveSpaceDocument(seedDoc)
                manager.reloadFromStore()
                let (zdLink, zdPin) = await host.invitation()
                let zdDoc = manager.spaces.first!
                let zdChild1 = zdDoc.items.first { $0.title == "ChildNote1" }!
                let zdChild2 = zdDoc.items.first { $0.title == "ChildNote2" }!
                let zdLoose = zdDoc.items.first { $0.title == "LooseNote" }!
                try reply([
                    "url": zdLink.shareableURL.absoluteString,
                    "pin": zdPin,
                    "revision": String(zdDoc.space.catalogRevision),
                    "opLogCount": String(zdDoc.opLog.count),
                    "hostDeviceId": identity.deviceId,
                    "child1Id": zdChild1.itemId,
                    "child2Id": zdChild2.itemId,
                    "looseId": zdLoose.itemId,
                ])
                continue
            case "inspect-zone-drag":
                manager.reloadFromStore()
                let zdDoc = manager.spaces.first!
                let zones: [[String: Any]] = (zdDoc.canvas?.zones ?? []).map { z in
                    ["zone_id": z.zoneId, "title": z.title, "revision": String(z.revision),
                     "x": z.boardPosition.x, "y": z.boardPosition.y]
                }
                let tracked = zdDoc.items.filter { !$0.deleted && !$0.itemId.hasPrefix("bulk-c") }.map { item -> [String: Any] in
                    let world = zdDoc.worldPosition(for: item)
                    return ["item_id": item.itemId, "title": item.title, "zone_id": item.zoneId ?? "",
                            "revision": String(item.revision), "x": world?.x ?? 0, "y": world?.y ?? 0]
                }
                let bulk: [[String: Any]] = zdDoc.items.filter { !$0.deleted && $0.itemId.hasPrefix("bulk-c") }.map { item in
                    let world = zdDoc.worldPosition(for: item)
                    return ["item_id": item.itemId, "revision": String(item.revision),
                            "x": world?.x ?? 0, "y": world?.y ?? 0]
                }
                try reply([
                    "revision": String(zdDoc.space.catalogRevision),
                    "opLogCount": String(zdDoc.opLog.count),
                    "zonesJson": String(decoding: try JSONSerialization.data(withJSONObject: zones), as: UTF8.self),
                    "itemsJson": String(decoding: try JSONSerialization.data(withJSONObject: tracked), as: UTF8.self),
                    "bulkJson": String(decoding: try JSONSerialization.data(withJSONObject: bulk), as: UTF8.self),
                ])
                continue
            case "seed-two-writers":
                try apply(.createZone(zoneId: "shared-zone", title: "Shared Zone", boardPosition:
                    SpaceBoardPosition(x: 100, y: 100, width: 360, height: 220, zIndex: 1)))
                let child = try manager.createNote(spaceId: id, title: "ChildNote",
                                                   noteText: "Owned by host",
                                                   boardPosition: SpaceBoardPosition(x: 120, y: 130,
                                                                                     width: 200, height: 100, zIndex: 2))
                try apply(.putItemInZone(itemId: child.itemId, baseItemRevision: child.revision,
                                         targetZoneId: "shared-zone", baseTargetZoneRevision: 1,
                                         targetWorldOrigin: nil))
                _ = try manager.createNote(spaceId: id, title: "LooseNote",
                                           noteText: "Outside zone",
                                           boardPosition: SpaceBoardPosition(x: 500, y: 100,
                                                                             width: 200, height: 100, zIndex: 3))
                let (link, pin) = await host.invitation()
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let zone = doc.canvasZone("shared-zone")!
                let storedChild = doc.items.first { $0.title == "ChildNote" }!
                let world = doc.worldPosition(for: storedChild)!
                try reply([
                    "url": link.shareableURL.absoluteString,
                    "pin": pin,
                    "revision": String(doc.space.catalogRevision),
                    "opLogCount": String(doc.opLog.count),
                    "zoneX": String(zone.boardPosition.x),
                    "zoneY": String(zone.boardPosition.y),
                    "zoneRev": String(zone.revision),
                    "childId": storedChild.itemId,
                    "childX": String(world.x),
                    "childY": String(world.y),
                    "childRev": String(storedChild.revision),
                    "childZone": storedChild.zoneId ?? "",
                    "childAuthor": storedChild.authorDeviceId,
                    "hostDeviceId": identity.deviceId,
                ])
                continue
            case "inspect-two-writers":
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let zone = doc.canvasZone("shared-zone")!
                let storedChild = doc.items.first { $0.title == "ChildNote" }!
                let world = doc.worldPosition(for: storedChild)!
                let looseExists = doc.items.contains { $0.title == "LooseNote" && !$0.deleted }
                try reply([
                    "revision": String(doc.space.catalogRevision),
                    "opLogCount": String(doc.opLog.count),
                    "zoneX": String(zone.boardPosition.x),
                    "zoneY": String(zone.boardPosition.y),
                    "zoneRev": String(zone.revision),
                    "childId": storedChild.itemId,
                    "childX": String(world.x),
                    "childY": String(world.y),
                    "childRev": String(storedChild.revision),
                    "childZone": storedChild.zoneId ?? "",
                    "childAuthor": storedChild.authorDeviceId,
                    "looseExists": looseExists ? "true" : "false",
                    "hostDeviceId": identity.deviceId,
                ])
                continue
            case "list-members":
                manager.reloadFromStore()
                let members: [[String: Any]] = manager.spaces.first!.members
                    .filter { $0.status == .approved }
                    .map { m in
                        ["deviceId": m.deviceId, "displayName": m.displayName,
                         "role": m.role.rawValue, "isTemporary": m.isTemporaryGuest]
                    }
                try reply([
                    "event": "MEMBERS-LIST",
                    "membersJson": String(decoding: try JSONSerialization.data(withJSONObject: members), as: UTF8.self),
                ])
                continue
            case let line where line.hasPrefix("revoke-device "):
                let targetId = String(line.dropFirst("revoke-device ".count))
                try await manager.revokeHostedDevice(spaceId: id, deviceId: targetId)
                let (newLink, newPin) = await host.invitation()
                try reply(["revoked": "true", "url": newLink.shareableURL.absoluteString, "pin": newPin])
                continue
            case "rotate": try await manager.rotateHostedInvite(spaceId: id)
            case "manual", "auto":
                try await manager.setHostedManualApproval(command == "manual", spaceId: id)
            case "approve", "approve-viewer", "deny":
                if command == "approve-viewer" {
                    for _ in 0..<100 where (await host.pendingRequests).isEmpty {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                let pending = await host.pendingRequests
                precondition(pending.count == 1)
                if command == "approve" { try await host.approve(requestId: pending[0].requestId) }
                else if command == "approve-viewer" { try await host.approve(requestId: pending[0].requestId, role: .viewer) }
                else { try await host.deny(requestId: pending[0].requestId) }
            case "seed-browser-rtc":
                try apply(.createZone(zoneId: "org-zone", title: "Owner Zone", boardPosition:
                    SpaceBoardPosition(x: 600, y: 20, width: 320, height: 190, zIndex: 5)))
                try apply(.createZone(zoneId: "shared-zone", title: "Shared Zone", boardPosition:
                    SpaceBoardPosition(x: 100, y: 100, width: 360, height: 220, zIndex: 1)))
                let child = try manager.createNote(spaceId: id, title: "ChildNote",
                                                   noteText: "Owned by host",
                                                   boardPosition: SpaceBoardPosition(x: 120, y: 130,
                                                                                     width: 200, height: 100, zIndex: 2))
                try apply(.putItemInZone(itemId: child.itemId, baseItemRevision: child.revision,
                                         targetZoneId: "shared-zone", baseTargetZoneRevision: 1,
                                         targetWorldOrigin: nil))
                let loose = try manager.createNote(spaceId: id, title: "LooseNote",
                                                   noteText: "Outside zone",
                                                   boardPosition: SpaceBoardPosition(x: 500, y: 100,
                                                                                     width: 200, height: 100, zIndex: 3))
                let (link, pin) = await host.invitation()
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let zone = doc.canvasZone("shared-zone")!
                try reply([
                    "url": link.shareableURL.absoluteString,
                    "pin": pin,
                    "revision": String(doc.space.catalogRevision),
                    "opLogCount": String(doc.opLog.count),
                    "zoneRev": String(zone.revision),
                    "childId": child.itemId,
                    "looseId": loose.itemId,
                    "hostDeviceId": identity.deviceId,
                ])
                continue
            case "inspect-browser-rtc":
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let zones: [[String: Any]] = (doc.canvas?.zones ?? []).map { z in
                    ["zone_id": z.zoneId, "title": z.title, "revision": String(z.revision),
                     "x": z.boardPosition.x, "y": z.boardPosition.y]
                }
                let items: [[String: Any]] = doc.items.filter { !$0.deleted }.map { item in
                    let world = doc.worldPosition(for: item)
                    return ["item_id": item.itemId, "title": item.title,
                            "zone_id": item.zoneId ?? "", "revision": String(item.revision),
                            "x": world?.x ?? 0, "y": world?.y ?? 0, "author": item.authorDeviceId]
                }
                let zonesJson = String(decoding: try JSONSerialization.data(withJSONObject: zones), as: UTF8.self)
                let itemsJson = String(decoding: try JSONSerialization.data(withJSONObject: items), as: UTF8.self)
                try reply([
                    "revision": String(doc.space.catalogRevision),
                    "opLogCount": String(doc.opLog.count),
                    "hostDeviceId": identity.deviceId,
                    "zonesJson": zonesJson,
                    "itemsJson": itemsJson,
                ])
                continue
            case "pause", "save":
                try await manager.changeHostedSpace(command == "pause" ? .pause : .save, spaceId: id)
                let space = manager.spaces.first!.space
                precondition(space.state == .paused && manager.activeInviteLinks[id] == nil)
                if command == "save" { precondition(space.mode == .folder && space.expiresAtMs == nil) }
                try reply(["state": space.state.rawValue])
                continue
            case "restart":
                manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: keys)
                host = try await manager.changeHostedSpace(.reopen, spaceId: id)!
                await host.setDragHandler { hostDragLog.append($0) }
                precondition(manager.spaces.first!.space.mode == .folder)
            case "org-drag-clear":
                hostDragLog.clear()
                try reply(["event": "ORG-DRAG-CLEARED"])
                continue
            case "org-drag-events":
                let encoded = String(decoding: try JSONSerialization.data(withJSONObject: hostDragLog.all()), as: UTF8.self)
                try reply(["event": "ORG-DRAG-EVENTS", "eventsJson": encoded])
                continue
            case let line where line.hasPrefix("org-drag-begin-zone "):
                let parts = line.split(separator: " ").map(String.init)
                let zoneId = parts[1]
                let rev: UInt64
                if parts.count >= 3, let parsed = UInt64(parts[2]) {
                    rev = parsed
                } else {
                    manager.reloadFromStore()
                    rev = manager.spaces.first!.canvasZone(zoneId)!.revision
                }
                let tok = await manager.beginHostedZoneDrag(spaceId: id, zoneId: zoneId, revision: rev)
                try reply(["event": "ORG-DRAG-BEGIN", "ok": tok != nil ? "true" : "false", "token": tok ?? "0"])
                continue
            case let line where line.hasPrefix("org-drag-begin-item "):
                let parts = line.split(separator: " ").map(String.init)
                let itemId = parts[1]
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let item = doc.items.first { $0.itemId == itemId && !$0.deleted }!
                let rev = parts.count >= 3 && parts[2] != "-" ? UInt64(parts[2])! : item.revision
                let zoneId: String? = parts.count >= 4 && parts[3] != "-" ? parts[3] : item.zoneId
                let zoneRev: UInt64? = parts.count >= 5 && parts[4] != "-"
                    ? UInt64(parts[4])
                    : zoneId.flatMap { doc.canvasZone($0)?.revision }
                let tok = await manager.beginHostedDrag(spaceId: id, itemId: itemId, revision: rev,
                                                        zoneId: zoneId, zoneRevision: zoneRev)
                try reply(["event": "ORG-DRAG-BEGIN", "ok": tok != nil ? "true" : "false", "token": tok ?? "0"])
                continue
            case let line where line.hasPrefix("org-drag-preview "):
                let parts = line.split(separator: " ").map(String.init)
                let ok = await manager.previewHostedDrag(spaceId: id, token: parts[1],
                                                         point: .init(x: Double(parts[2])!, y: Double(parts[3])!))
                try reply(["event": "ORG-DRAG-PREVIEW", "ok": ok ? "true" : "false"])
                continue
            case let line where line.hasPrefix("org-drag-cancel "):
                let parts = line.split(separator: " ").map(String.init)
                let ok = await manager.cancelHostedDrag(spaceId: id, token: parts[1])
                try reply(["event": "ORG-DRAG-CANCEL", "ok": ok ? "true" : "false"])
                continue
            case let line where line.hasPrefix("org-drag-finish-zone "):
                let parts = line.split(separator: " ").map(String.init)
                let tok = parts[1]
                let zoneId = parts[2]
                let x = Double(parts[3])!
                let y = Double(parts[4])!
                let rev: UInt64
                if parts.count >= 6, let parsed = UInt64(parts[5]) {
                    rev = parsed
                } else {
                    manager.reloadFromStore()
                    rev = manager.spaces.first!.canvasZone(zoneId)!.revision
                }
                let res = await manager.finishHostedZoneDrag(spaceId: id, token: tok, zoneId: zoneId,
                                                             revision: rev, point: .init(x: x, y: y))
                try reply(["event": "ORG-DRAG-FINISH", "status": res.status.rawValue,
                           "revision": res.revision.map(String.init) ?? ""])
                continue
            case let line where line.hasPrefix("org-drag-finish-item "):
                let parts = line.split(separator: " ").map(String.init)
                let tok = parts[1]
                let itemId = parts[2]
                let x = Double(parts[3])!
                let y = Double(parts[4])!
                manager.reloadFromStore()
                let doc = manager.spaces.first!
                let item = doc.items.first { $0.itemId == itemId && !$0.deleted }!
                let rev = parts.count >= 6 && parts[5] != "-" ? UInt64(parts[5])! : item.revision
                let zoneId: String? = parts.count >= 7 && parts[6] != "-" ? parts[6] : item.zoneId
                let zoneRev: UInt64? = parts.count >= 8 && parts[7] != "-"
                    ? UInt64(parts[7])
                    : zoneId.flatMap { doc.canvasZone($0)?.revision }
                let res = await manager.finishHostedDrag(spaceId: id, token: tok, itemId: itemId, revision: rev,
                                                         point: .init(x: x, y: y), zoneId: zoneId, zoneRevision: zoneRev)
                try reply(["event": "ORG-DRAG-FINISH", "status": res.status.rawValue,
                           "revision": res.revision.map(String.init) ?? ""])
                continue
            case let line where line.hasPrefix("org-display-zone "):
                let zoneId = String(line.dropFirst("org-display-zone ".count))
                let pt = await manager.hostedDisplayPosition(spaceId: id, forZone: zoneId)
                try reply(["event": "ORG-DISPLAY-ZONE", "zoneId": zoneId,
                           "x": pt.map { String($0.x) } ?? "", "y": pt.map { String($0.y) } ?? ""])
                continue
            case let line where line.hasPrefix("org-display-item "):
                let itemId = String(line.dropFirst("org-display-item ".count))
                let pt = await manager.hostedDisplayPosition(spaceId: id, forItem: itemId)
                try reply(["event": "ORG-DISPLAY-ITEM", "itemId": itemId,
                           "x": pt.map { String($0.x) } ?? "", "y": pt.map { String($0.y) } ?? ""])
                continue
            case let line where line.hasPrefix("org-move-bypass "):
                let parts = line.split(separator: " ").map(String.init)
                var blocked = false
                do {
                    try manager.moveItemOnBoard(spaceId: id, itemId: parts[1],
                                                position: .init(x: Double(parts[2])!, y: Double(parts[3])!,
                                                                width: 200, height: 100, zIndex: 1))
                } catch {
                    blocked = true
                }
                try reply(["event": "ORG-MOVE-BYPASS", "blocked": blocked ? "true" : "false"])
                continue
            case "org-active-drags":
                let list: [[String: Any]] = await manager.hostedActiveDrags(spaceId: id).map { d in
                    var row: [String: Any] = ["targetKind": d.target.kindName, "targetId": d.target.id,
                                              "peerId": d.peerID, "token": d.token]
                    if let z = d.target.parentZoneID { row["zoneId"] = z }
                    if let p = d.preview { row["x"] = p.x; row["y"] = p.y }
                    return row
                }
                try reply(["event": "ORG-ACTIVE-DRAGS",
                           "dragsJson": String(decoding: try JSONSerialization.data(withJSONObject: list), as: UTF8.self)])
                continue
            case let line where line.hasPrefix("seed-file-status "):
                struct SeedFileStatusInput: Decodable {
                    let ownerDeviceId: String
                    let ownerPublicKeyB64: String
                    let receiverDeviceId: String?
                    let receiverPublicKeyB64: String?
                    let orgFilePath: String
                    let orgFileSha256: String
                    let orgFileSize: UInt64
                    let orgFileMtimeMs: Int64
                    let guestFile1Path: String?
                    let guestFile1Sha256: String
                    let guestFile1Size: UInt64
                    let guestFile2Sha256: String
                    let guestFile2Size: UInt64
                }
                let rawJson = String(line.dropFirst("seed-file-status ".count))
                let cfg = try JSONDecoder().decode(SeedFileStatusInput.self, from: Data(rawJson.utf8))
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                var fsDoc = try store.loadSpaceDocument(spaceId: id)!.migratedToCanvas()
                // Approved trusted owner guest (separate from temporary observers).
                fsDoc.members.append(SpaceDeviceMember(
                    deviceId: cfg.ownerDeviceId,
                    publicKeyB64: cfg.ownerPublicKeyB64,
                    displayName: "OwnerGuest",
                    deviceLabel: "macOS",
                    role: .member,
                    status: .approved,
                    isTemporaryGuest: false,
                    joinedAtMs: nowMs,
                    lastSeenAtMs: nowMs,
                    accessGeneration: fsDoc.space.accessGeneration
                ))
                // A second persistent identity lets the receiver restart mid-download.
                if let receiver = cfg.receiverDeviceId, let key = cfg.receiverPublicKeyB64 {
                    fsDoc.members.append(SpaceDeviceMember(
                        deviceId: receiver, publicKeyB64: key, displayName: "Receiver",
                        deviceLabel: "macOS", role: .viewer, status: .approved,
                        isTemporaryGuest: false, joinedAtMs: nowMs, lastSeenAtMs: nowMs,
                        accessGeneration: fsDoc.space.accessGeneration
                    ))
                }
                // Organizer file (host HAS local binding).
                fsDoc.items.append(SpaceItem(
                    itemId: "org-file-1", spaceId: id, kind: .file, authorDeviceId: identity.deviceId,
                    title: "OrgDoc.txt",
                    file: SpaceFileMetadata(
                        sourceDeviceId: identity.deviceId, displayName: "OrgDoc.txt", relativePath: "OrgDoc.txt",
                        sizeBytes: cfg.orgFileSize, mimeType: "text/plain",
                        contentVersion: "v1-org", sha256Hex: cfg.orgFileSha256, availability: .available
                    ),
                    boardPosition: SpaceBoardPosition(x: 40, y: 40, width: 220, height: 140, zIndex: 1),
                    revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
                ))
                // Guest-owned files (host has NO local bindings for these!).
                fsDoc.items.append(SpaceItem(
                    itemId: "guest-file-1", spaceId: id, kind: .file, authorDeviceId: cfg.ownerDeviceId,
                    title: "GuestOne.txt",
                    file: SpaceFileMetadata(
                        sourceDeviceId: cfg.ownerDeviceId, displayName: "GuestOne.txt", relativePath: "GuestOne.txt",
                        sizeBytes: cfg.guestFile1Size, mimeType: "text/plain",
                        contentVersion: "v1-g1", sha256Hex: cfg.guestFile1Sha256, availability: .available
                    ),
                    boardPosition: SpaceBoardPosition(x: 300, y: 40, width: 220, height: 140, zIndex: 2),
                    revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
                ))
                fsDoc.items.append(SpaceItem(
                    itemId: "guest-file-2", spaceId: id, kind: .file, authorDeviceId: cfg.ownerDeviceId,
                    title: "GuestTwo.txt",
                    file: SpaceFileMetadata(
                        sourceDeviceId: cfg.ownerDeviceId, displayName: "GuestTwo.txt", relativePath: "GuestTwo.txt",
                        sizeBytes: cfg.guestFile2Size, mimeType: "text/plain",
                        contentVersion: "v1-g2", sha256Hex: cfg.guestFile2Sha256, availability: .available
                    ),
                    boardPosition: SpaceBoardPosition(x: 560, y: 40, width: 220, height: 140, zIndex: 3),
                    revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
                ))
                fsDoc.space.catalogRevision += 1
                try store.saveSpaceDocument(fsDoc)
                try store.saveLocalBindings([
                    SpaceLocalFileBinding(
                        itemId: "org-file-1", spaceId: id, localPath: cfg.orgFilePath,
                        volumeIdentifier: "loopback-org-vol", volumeName: "LoopbackOrg",
                        expectedSizeBytes: cfg.orgFileSize, expectedModifiedAtMs: cfg.orgFileMtimeMs,
                        verifiedContentVersion: "v1-org", verifiedSha256Hex: cfg.orgFileSha256,
                        bookmarkB64: nil, readable: true, lastCheckedAtMs: nowMs
                    )
                ], spaceId: id)
                manager.reloadFromStore()
                await host.catalogChanged(fsDoc.space.catalogRevision)
                await host.reverifyOrganizerFiles()
                let (fsLink, fsPin) = await host.invitation()
                try reply([
                    "event": "FILE-STATUS-SEEDED",
                    "hostDeviceId": identity.deviceId,
                    "publicKeyHash": Data(SHA256.hash(data: Data(identity.publicKeyB64.utf8))).base64EncodedString(),
                    "spaceId": id,
                    "url": fsLink.shareableURL.absoluteString,
                    "pin": fsPin,
                    "revision": String(fsDoc.space.catalogRevision),
                    "opLogCount": String(fsDoc.opLog.count),
                    "accessGeneration": String(fsDoc.space.accessGeneration),
                ])
                continue
            case let line where line.hasPrefix("request-transfer "):
                let transferId = await host.requestTransfer(itemId: String(line.dropFirst("request-transfer ".count)))
                try reply(["event": "TRANSFER-REQUEST", "transferId": transferId ?? ""])
                continue
            case let line where line.hasPrefix("cancel-transfer "):
                let transferId = String(line.dropFirst("cancel-transfer ".count))
                await host.cancelTransfer(transferId: transferId)
                try reply(["event": "TRANSFER-CANCEL", "transferId": transferId])
                continue
            case let line where line.hasPrefix("interrupt-direct "):
                await host.interruptDirectForTesting(String(line.dropFirst("interrupt-direct ".count)))
            case "short-lease":
                await host.shortenNextLeaseForTesting()
                try reply(["event": "SHORT-LEASE"])
            case "active-transfers":
                let ids = await host.activeTransferGrants().map(\.transferId).sorted()
                let ready = await host.readyTransferIds().sorted()
                try reply(["event": "TRANSFER-LIST", "ids": ids.joined(separator: ","),
                       "readyIds": ready.joined(separator: ",")])
                continue
            case "inspect-file-status":
                manager.reloadFromStore()
                let fsDoc = manager.spaces.first!
                let statuses = await host.allFileStatuses()
                let metrics = await host.fileStatusMetrics()
                var statusRows: [String: [String: Any]] = [:]
                for (k, v) in statuses {
                    var row: [String: Any] = [
                        "availability": v.effectiveAvailability.rawValue,
                        "verificationState": v.verificationState.rawValue,
                        "reason": v.reason.rawValue,
                        "isOriginalVerified": v.isOriginalVerified,
                        "canStartTransfer": v.canStartTransfer,
                    ]
                    if let fh = v.failedHealth { row["failedHealth"] = fh.rawValue }
                    statusRows[k] = row
                }
                let encoded = String(decoding: try JSONSerialization.data(withJSONObject: statusRows), as: UTF8.self)
                try reply([
                    "event": "FILE-STATUS-INSPECT",
                    "revision": String(fsDoc.space.catalogRevision),
                    "opLogCount": String(fsDoc.opLog.count),
                    "accessGeneration": String(fsDoc.space.accessGeneration),
                    "documentLoads": String(metrics.documentLoads),
                    "documentWrites": String(metrics.documentWrites),
                    "acceptedReports": String(metrics.acceptedReports),
                    "rejectedReports": String(metrics.rejectedReports),
                    "statusesJson": encoded,
                ])
                continue
            case "reverify-org-file":
                await host.reverifyOrganizerFiles(itemIds: ["org-file-1"])
                let orgSt = await host.fileStatus(for: "org-file-1")
                try reply([
                    "event": "ORG-FILE-REVERIFIED",
                    "availability": orgSt?.effectiveAvailability.rawValue ?? "none",
                    "verificationState": orgSt?.verificationState.rawValue ?? "none",
                    "isOriginalVerified": (orgSt?.isOriginalVerified == true) ? "true" : "false",
                ])
                continue
            case "revoke":
                let trusted = manager.spaces.first!.members.first {
                    !$0.isTemporaryGuest && $0.role != .organizer && $0.status == .approved
                }!
                try await manager.revokeHostedDevice(spaceId: id, deviceId: trusted.deviceId)
            case "delete":
                try await manager.changeHostedSpace(.delete, spaceId: id)
                precondition(manager.spaces.isEmpty)
                try reply(["state": "deleted"])
                continue
            default: break
            }
            let (link, pin) = await host.invitation()
            manager.reloadFromStore()
            precondition(manager.activeInviteLinks[id] == link)
            let count = manager.spaces.first!.members.filter { $0.status == .approved }.count
            try reply(["url": link.shareableURL.absoluteString, "pin": pin, "members": String(count)])
        }
    }
}
