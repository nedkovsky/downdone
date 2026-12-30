import Foundation

private struct CommandFixture: Decodable {
    struct Point: Decodable { let x: Double; let y: Double }
    struct Bounds: Decodable { let x: Double; let y: Double; let width: Double; let height: Double }
    struct Object: Decodable { let kind: String; let id: String; let x: Double; let y: Double
        let width: Double; let height: Double; let z_index: Int }
    struct Placement: Decodable { let kind: String; let id: String; let x: Double; let y: Double }
    let point: Point
    let batch: [Point]
    let objects: [Object]
    let bounds: Bounds
    let arranged: [Placement]
}

@main
struct VerifySpaceCanvasCommands {
    @MainActor
    static func main() async throws {
        let fixturePath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "fixtures/stage7/canvas-commands.json"
        let fixture = try JSONDecoder().decode(CommandFixture.self, from: Data(contentsOf: URL(fileURLWithPath: fixturePath)))
        let point = SpaceCanvasPoint(x: fixture.point.x, y: fixture.point.y)
        precondition(SharedSpaceCanvasCommands.batchPoints(at: point, count: fixture.batch.count).map { [$0.x, $0.y] }
                     == fixture.batch.map { [$0.x, $0.y] }, "batch placement fixture mismatch")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("downdone-s5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let keyStore = InMemorySharedSpaceKeyStore()
        let manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: keyStore)
        let created = try manager.createSpace(title: "S5 import", mode: .folder, organizerDisplayName: "Test", nowMs: 1_000)
        let spaceId = created.document.space.spaceId

        let firstSource = root.appendingPathComponent("first.txt")
        let secondSource = root.appendingPathComponent("second.txt")
        try Data("first source remains".utf8).write(to: firstSource)
        try Data("second source remains".utf8).write(to: secondSource)
        do {
            _ = try manager.importCanvasCommands(spaceId: spaceId, commands: [
                .image(Data("invalid".utf8), fileExtension: "png")
            ], at: point, nowMs: 1_050)
            fatalError("invalid image accepted")
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {}
        let imported = try manager.importCanvasCommands(spaceId: spaceId, commands: [
            .files([firstSource, secondSource]),
            .text("pasted text", title: "Pasted text"),
            .link("https://example.com/item", title: "Example"),
            .image(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgZGIGAAAOAAfXb+R4AAAAAElFTkSuQmCC")!, fileExtension: "png"),
        ], at: point, nowMs: 1_100)
        precondition(imported.count == 5, "expected two files, text, URL, and image")
        precondition(FileManager.default.fileExists(atPath: firstSource.path) && FileManager.default.fileExists(atPath: secondSource.path),
                     "import touched an original source")
        guard let persisted = try SharedSpaceStore(directoryURL: root).loadSpaceDocument(spaceId: spaceId) else {
            fatalError("created space was not persisted")
        }
        precondition(persisted.items.filter { $0.kind == .note && !$0.deleted }.count == 1)
        precondition(persisted.items.filter { $0.kind == .link && !$0.deleted }.count == 1)
        precondition(persisted.items.filter { $0.kind == .file && !$0.deleted }.count == 3)
        let positioned = persisted.items.filter { !$0.deleted }.sorted { $0.title < $1.title }
        let expectedPoints = SharedSpaceCanvasCommands.batchPoints(at: point, count: 5)
        let importedPoints = positioned.compactMap { $0.boardPosition }.sorted { $0.x < $1.x }
        precondition(importedPoints.map { [$0.x, $0.y] } == expectedPoints.map { [$0.x, $0.y] },
                     "imports must use one shared sequential offset")
        let bindings = try SharedSpaceStore(directoryURL: root).loadLocalBindings(spaceId: spaceId)
        precondition(bindings.count == 3, "file and image imports must retain owner-only local bindings")
        precondition(bindings.allSatisfy { !$0.localPath.isEmpty })

        let plan = try await manager.arrangeCanvas(spaceId: spaceId, expectedRevision: persisted.space.catalogRevision, nowMs: 1_200)
        precondition(plan.baseCatalogRevision == persisted.space.catalogRevision)
        do {
            _ = try await manager.arrangeCanvas(spaceId: spaceId, expectedRevision: persisted.space.catalogRevision, nowMs: 1_250)
            fatalError("stale catalog revision was accepted")
        } catch {}
        let reopened = SharedSpacesManager(storeDirectoryURL: root, keyStore: keyStore)
        reopened.reloadFromStore(nowMs: 1_300)
        guard let afterReopen = reopened.spaces.first(where: { $0.space.spaceId == spaceId }) else {
            fatalError("space did not reopen")
        }
        let reopenedFromDisk = try SharedSpaceStore(directoryURL: root).loadSpaceDocument(spaceId: spaceId)!
        precondition(afterReopen.items == reopenedFromDisk.items)
        for placement in plan.placements {
            let stored = afterReopen.items.first { $0.itemId == placement.entityId }
            precondition(stored?.boardPosition == placement.position, "reopened frame differs from Arrange")
        }
        precondition(afterReopen.items.filter { !$0.deleted }.allSatisfy { $0.boardPosition != nil })
        guard let imageItem = reopenedFromDisk.items.first(where: { $0.kind == .file && $0.file?.relativePath.hasPrefix("snap-") == true }),
              let imageRef = imageItem.file?.relativePath else { fatalError("managed image snapshot is missing") }
        let snapshotURL = root.appendingPathComponent("snapshots", isDirectory: true).appendingPathComponent(imageRef)
        precondition(FileManager.default.fileExists(atPath: snapshotURL.path))
        let store = try SharedSpaceStore(directoryURL: root)
        try store.releaseDeletedSnapshot(spaceId: spaceId, itemId: imageItem.itemId)
        precondition(FileManager.default.fileExists(atPath: snapshotURL.path), "live snapshot was removed")
        try store.deleteSpaceDocument(spaceId: spaceId)
        precondition(!FileManager.default.fileExists(atPath: snapshotURL.path), "orphaned managed snapshot was retained")
        precondition(FileManager.default.fileExists(atPath: firstSource.path) && FileManager.default.fileExists(atPath: secondSource.path),
                     "space deletion removed an original")

        let geometryDoc = try fixtureDocument(fixture)
        let bounds = SharedSpaceCanvasCommands.fitBounds(for: geometryDoc)!
        precondition(bounds == SharedSpaceCanvasBounds(x: fixture.bounds.x, y: fixture.bounds.y,
                                                       width: fixture.bounds.width, height: fixture.bounds.height),
                     "Fit bounds fixture mismatch")
        let geometryPlan = SharedSpaceCanvasCommands.arrangePlan(for: geometryDoc)
        let actualArranged = geometryPlan.placements.map {
            "\($0.entityKind)|\($0.entityId)|\($0.position.x)|\($0.position.y)"
        }
        let expectedArranged = fixture.arranged.map { "\($0.kind)|\($0.id)|\($0.x)|\($0.y)" }
        precondition(actualArranged == expectedArranged, "Arrange fixture mismatch: \(actualArranged)")
        let applied = try SharedSpaceCanvasCommands.applyingArrange(geometryPlan, to: geometryDoc)
        precondition(applied.space.catalogRevision == geometryDoc.space.catalogRevision + 1)
        do {
            _ = try SharedSpaceCanvasCommands.applyingArrange(geometryPlan, to: applied)
            fatalError("stale Arrange plan was accepted")
        } catch {}
        print("S5 canvas commands passed")
    }

    private static func fixtureDocument(_ fixture: CommandFixture) throws -> SharedSpaceDocument {
        let now: Int64 = 1
        let organizer = SpaceDeviceMember(deviceId: "owner", publicKeyB64: "AA==", displayName: "Owner", deviceLabel: nil,
                                          role: .organizer, status: .approved, isTemporaryGuest: false,
                                          joinedAtMs: now, lastSeenAtMs: now, accessGeneration: 1)
        let space = SharedSpace(spaceId: "fixture", title: "Fixture", organizerDeviceId: "owner", mode: .folder,
                                preferredView: .board, state: .active, createdAtMs: now, expiresAtMs: nil,
                                catalogRevision: 5, accessGeneration: 1, lastSyncedAtMs: now)
        var items: [SpaceItem] = []
        var zones: [SpaceCanvasZone] = []
        for object in fixture.objects {
            let frame = SpaceBoardPosition(x: object.x, y: object.y, width: object.width, height: object.height,
                                           zIndex: object.z_index)
            if object.kind == "zone" {
                zones.append(SpaceCanvasZone(zoneId: object.id, title: "Zone \(object.id)", authorDeviceId: "owner",
                                             revision: 1, boardPosition: frame))
            } else {
                items.append(SpaceItem(itemId: object.id, spaceId: "fixture", kind: .note, authorDeviceId: "owner",
                                       parentFolderId: nil, title: object.id, noteText: "", linkURL: nil, file: nil,
                                       boardPosition: frame, revision: 1, createdAtMs: now, updatedAtMs: now, deleted: false))
            }
        }
        let document = SharedSpaceDocument(space: space, members: [organizer], items: items, opLog: [], invites: [],
                                           canvas: SpaceCanvasLayout(schemaVersion: 1, zones: zones))
        try document.validateCanvas()
        return document
    }
}
