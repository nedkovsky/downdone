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
            case "rotate": try await manager.rotateHostedInvite(spaceId: id)
            case "manual", "auto":
                try await manager.setHostedManualApproval(command == "manual", spaceId: id)
            case "approve", "deny":
                let pending = await host.pendingRequests
                precondition(pending.count == 1)
                if command == "approve" { try await host.approve(requestId: pending[0].requestId) }
                else { try await host.deny(requestId: pending[0].requestId) }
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
                precondition(manager.spaces.first!.space.mode == .folder)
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
