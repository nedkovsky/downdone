import Darwin
import Foundation

struct SharedSpaceStoreMeta: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAtMs = "updated_at_ms"
    }
}

struct SharedSpaceDocument: Codable, Equatable, Sendable {
    var space: SharedSpace
    var members: [SpaceDeviceMember]
    var items: [SpaceItem]
    var opLog: [SpaceOperation]
    var invites: [SpaceInviteRecord]
    var canvas: SpaceCanvasLayout? = nil
    var compactedThroughSequence: UInt64? = nil

    enum CodingKeys: String, CodingKey {
        case space
        case members
        case items
        case opLog = "op_log"
        case invites
        case canvas
        case compactedThroughSequence = "compacted_through_sequence"
    }
}

extension SharedSpaceDocument {
    /// Migration is explicit. Listing v1 rooms must not rewrite their signed history or reopen them.
    func migratedToCanvas() throws -> Self {
        try validateCanvas()
        var result = self
        if result.canvas == nil {
            result.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: [])
        }
        for index in items.indices where items[index].boardPosition == nil {
            result.items[index].boardPosition = .grid(at: index)
        }
        try result.validateCanvas()
        return result
    }

    func canvasZone(_ zoneId: String) -> SpaceCanvasZone? {
        canvas?.zones.first { $0.zoneId == zoneId }
    }

    func validateCanvas() throws {
        guard let canvas else {
            guard !items.contains(where: { $0.zoneId != nil }) else {
                throw SharedSpaceStoreError.corruptMetadata("Missing canvas")
            }
            return
        }
        guard canvas.schemaVersion == 1 else {
            throw SharedSpaceStoreError.unsupportedSchemaVersion(canvas.schemaVersion)
        }
        guard canvas.zones.count <= SharedSpaceLimits.current.maxItemsPerSpace else {
            throw SharedSpaceStoreError.corruptMetadata("Too many zones")
        }
        var origins = [String: SpaceBoardPosition]()
        for zone in canvas.zones {
            guard !zone.zoneId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (try? SharedSpaceValidator.validateIdentifier(zone.zoneId, field: "zone_id")) != nil,
                  origins[zone.zoneId] == nil,
                  !zone.authorDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (try? SharedSpaceValidator.validateIdentifier(zone.authorDeviceId, field: "author_device_id")) != nil,
                  zone.revision > 0,
                  (try? SharedSpaceValidator.validateTitle(zone.title)) != nil,
                  zone.boardPosition.isValidCanvasFrame else {
                throw SharedSpaceStoreError.corruptMetadata("Invalid canvas zone")
            }
            origins[zone.zoneId] = zone.boardPosition
        }
        for item in items {
            if let id = item.zoneId {
                guard let origin = origins[id], let position = item.boardPosition,
                      position.isValidCanvasFrame,
                      (origin.x + position.x).isFinite, (origin.y + position.y).isFinite else {
                    throw SharedSpaceStoreError.corruptMetadata("Invalid zone membership")
                }
            } else if let position = item.boardPosition, !position.isValidCanvasFrame {
                throw SharedSpaceStoreError.corruptMetadata("Invalid item position")
            }
        }
    }

    func worldPosition(for item: SpaceItem) -> SpaceBoardPosition? {
        guard let local = item.boardPosition, local.isValidCanvasFrame else { return nil }
        guard let id = item.zoneId else { return local }
        guard let zone = canvasZone(id) else { return nil }
        return Self.translated(local, by: zone)
    }

    @discardableResult
    mutating func createZone(
        zoneId: String,
        title: String,
        authorDeviceId: String,
        boardPosition: SpaceBoardPosition
    ) throws -> SpaceCanvasZone {
        var draft = self
        try draft.validateCanvasForMutation()
        do {
            try SharedSpaceValidator.validateIdentifier(zoneId, field: "zone_id")
            if zoneId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SharedSpaceValidationError.emptyField("zone_id")
            }
            let cleanTitle = try SharedSpaceValidator.validateTitle(title)
            try SharedSpaceValidator.validateIdentifier(authorDeviceId, field: "author_device_id")
            if authorDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SharedSpaceValidationError.emptyField("author_device_id")
            }
            guard boardPosition.isValidCanvasFrame else {
                throw SpaceCanvasError.invalidGeometry("invalid zone frame")
            }
            if let existing = draft.canvas {
                if existing.zones.contains(where: { $0.zoneId == zoneId }) {
                    throw SpaceCanvasError.duplicateZoneId(zoneId)
                }
                if existing.zones.count >= SharedSpaceLimits.current.maxItemsPerSpace {
                    throw SpaceCanvasError.zoneLimitExceeded
                }
            }

            let zone = SpaceCanvasZone(
                zoneId: zoneId,
                title: cleanTitle,
                authorDeviceId: authorDeviceId,
                revision: 1,
                boardPosition: boardPosition
            )
            if draft.canvas == nil {
                draft.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: [])
            }
            draft.canvas?.zones.append(zone)
            self = draft
            return zone
        } catch let error as SharedSpaceValidationError {
            throw SpaceCanvasError.validation(error)
        }
    }

    @discardableResult
    mutating func renameZone(
        zoneId: String,
        newTitle: String
    ) throws -> SpaceCanvasZone {
        var draft = self
        try draft.validateCanvasForMutation()
        let cleanTitle: String
        do {
            cleanTitle = try SharedSpaceValidator.validateTitle(newTitle)
        } catch let error as SharedSpaceValidationError {
            throw SpaceCanvasError.validation(error)
        }
        guard let zoneIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == zoneId }),
              var zone = draft.canvas?.zones[zoneIdx] else {
            throw SpaceCanvasError.zoneNotFound(zoneId)
        }
        let nextRev = try Self.checkedIncrement(zone.revision)
        zone.title = cleanTitle
        zone.revision = nextRev
        draft.canvas?.zones[zoneIdx] = zone
        self = draft
        return zone
    }

    /// Move only the zone's world origin and bump its revision.
    /// Child local positions, revisions, and timestamps are left untouched.
    @discardableResult
    mutating func moveZone(
        zoneId: String,
        worldOrigin: SpaceCanvasPoint
    ) throws -> SpaceCanvasZone {
        var draft = self
        try draft.validateCanvasForMutation()
        guard worldOrigin.isValidCanvasPoint else {
            throw SpaceCanvasError.invalidGeometry("invalid zone origin")
        }
        guard let zoneIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == zoneId }),
              let currentZone = draft.canvas?.zones[zoneIdx] else {
            throw SpaceCanvasError.zoneNotFound(zoneId)
        }
        let nextRev = try Self.checkedIncrement(currentZone.revision)
        let movedPos = SpaceBoardPosition(
            x: worldOrigin.x,
            y: worldOrigin.y,
            width: currentZone.boardPosition.width,
            height: currentZone.boardPosition.height,
            zIndex: currentZone.boardPosition.zIndex
        )
        guard movedPos.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("invalid zone frame")
        }
        let movedZone = SpaceCanvasZone(
            zoneId: currentZone.zoneId,
            title: currentZone.title,
            authorDeviceId: currentZone.authorDeviceId,
            revision: nextRev,
            boardPosition: movedPos
        )
        for item in draft.items where item.zoneId == zoneId {
            guard let local = item.boardPosition,
                  Self.translated(local, by: movedZone) != nil else {
                throw SpaceCanvasError.invalidGeometry("zone move overflows child position")
            }
        }

        draft.canvas?.zones[zoneIdx] = movedZone
        self = draft
        return movedZone
    }

    /// Dissolve a zone while keeping every item at its exact world position.
    /// Deleted items have `zoneId` cleared without resurrecting them.
    @discardableResult
    mutating func dissolveZone(
        zoneId: String,
        updatedAtMs: Int64? = nil
    ) throws -> [String] {
        var draft = self
        try draft.validateCanvasForMutation()
        guard let zoneIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == zoneId }),
              let zone = draft.canvas?.zones[zoneIdx] else {
            throw SpaceCanvasError.zoneNotFound(zoneId)
        }

        var detached: [(index: Int, world: SpaceBoardPosition, nextRev: UInt64?)] = []
        for idx in draft.items.indices where draft.items[idx].zoneId == zoneId {
            guard let local = draft.items[idx].boardPosition,
                  let world = Self.translated(local, by: zone) else {
                throw SpaceCanvasError.invalidGeometry("invalid child position")
            }
            let nextRev: UInt64? = draft.items[idx].deleted
                ? nil
                : try Self.checkedIncrement(draft.items[idx].revision)
            detached.append((idx, world, nextRev))
        }

        draft.canvas?.zones.remove(at: zoneIdx)
        var activeIds: [String] = []
        for entry in detached {
            draft.items[entry.index].zoneId = nil
            draft.items[entry.index].boardPosition = entry.world
            if let rev = entry.nextRev {
                draft.items[entry.index].revision = rev
                if let ts = updatedAtMs {
                    draft.items[entry.index].updatedAtMs = ts
                }
                activeIds.append(draft.items[entry.index].itemId)
            }
        }
        self = draft
        return activeIds
    }

    @discardableResult
    mutating func putItemInZone(
        itemId: String,
        targetZoneId: String,
        targetWorldOrigin: SpaceCanvasPoint? = nil,
        updatedAtMs: Int64? = nil
    ) throws -> SpaceCanvasItemPlacement {
        var draft = self
        try draft.validateCanvasForMutation()
        guard let zoneIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == targetZoneId }),
              let targetZone = draft.canvas?.zones[zoneIdx] else {
            throw SpaceCanvasError.zoneNotFound(targetZoneId)
        }
        guard let itemIdx = draft.items.firstIndex(where: { $0.itemId == itemId }) else {
            throw SpaceCanvasError.itemNotFound(itemId)
        }

        let item = draft.items[itemIdx]
        guard item.spaceId == draft.space.spaceId else {
            throw SpaceCanvasError.invalidCanvas("cross-space item")
        }
        guard !item.deleted else {
            throw SpaceCanvasError.itemDeleted(itemId)
        }
        if let existing = item.zoneId {
            throw SpaceCanvasError.itemAlreadyInZone(existing)
        }
        guard let oldPos = item.boardPosition, oldPos.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("item has no valid board position")
        }
        let origin = targetWorldOrigin ?? SpaceCanvasPoint(x: oldPos.x, y: oldPos.y)
        let (local, world) = try Self.toLocalPosition(worldOrigin: origin, template: oldPos, zone: targetZone)
        let nextItemRev = try Self.checkedIncrement(item.revision)
        let nextZoneRev = try Self.checkedIncrement(targetZone.revision)

        draft.items[itemIdx].zoneId = targetZoneId
        draft.items[itemIdx].boardPosition = local
        draft.items[itemIdx].revision = nextItemRev
        if let ts = updatedAtMs {
            draft.items[itemIdx].updatedAtMs = ts
        }
        draft.canvas?.zones[zoneIdx].revision = nextZoneRev
        self = draft

        return SpaceCanvasItemPlacement(
            zoneId: targetZoneId,
            localPosition: local,
            worldPosition: world,
            itemRevision: nextItemRev
        )
    }

    @discardableResult
    mutating func transferItemZone(
        itemId: String,
        sourceZoneId: String,
        targetZoneId: String,
        targetWorldOrigin: SpaceCanvasPoint? = nil,
        updatedAtMs: Int64? = nil
    ) throws -> SpaceCanvasItemPlacement {
        var draft = self
        try draft.validateCanvasForMutation()
        guard sourceZoneId != targetZoneId else {
            throw SpaceCanvasError.sameZoneTransfer(sourceZoneId)
        }
        guard let zones = draft.canvas?.zones,
              let srcIdx = zones.firstIndex(where: { $0.zoneId == sourceZoneId }) else {
            throw SpaceCanvasError.zoneNotFound(sourceZoneId)
        }
        guard let dstIdx = zones.firstIndex(where: { $0.zoneId == targetZoneId }) else {
            throw SpaceCanvasError.zoneNotFound(targetZoneId)
        }
        guard let itemIdx = draft.items.firstIndex(where: { $0.itemId == itemId }) else {
            throw SpaceCanvasError.itemNotFound(itemId)
        }

        let item = draft.items[itemIdx]
        guard item.spaceId == draft.space.spaceId else {
            throw SpaceCanvasError.invalidCanvas("cross-space item")
        }
        guard !item.deleted else {
            throw SpaceCanvasError.itemDeleted(itemId)
        }
        guard let actualZoneId = item.zoneId else {
            throw SpaceCanvasError.itemNotInZone(itemId)
        }
        guard actualZoneId == sourceZoneId else {
            throw SpaceCanvasError.zoneMembershipMismatch(expected: sourceZoneId, actual: actualZoneId)
        }
        guard let template = item.boardPosition, template.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("item has no valid board position")
        }
        let origin: SpaceCanvasPoint
        if let targetWorldOrigin {
            origin = targetWorldOrigin
        } else {
            guard let currentWorld = draft.worldPosition(for: item) else {
                throw SpaceCanvasError.invalidGeometry("invalid current position")
            }
            origin = SpaceCanvasPoint(x: currentWorld.x, y: currentWorld.y)
        }

        let sourceZone = zones[srcIdx]
        let targetZone = zones[dstIdx]
        let (local, world) = try Self.toLocalPosition(worldOrigin: origin, template: template, zone: targetZone)
        let nextItemRev = try Self.checkedIncrement(item.revision)
        let nextSrcRev = try Self.checkedIncrement(sourceZone.revision)
        let nextDstRev = try Self.checkedIncrement(targetZone.revision)

        draft.items[itemIdx].zoneId = targetZoneId
        draft.items[itemIdx].boardPosition = local
        draft.items[itemIdx].revision = nextItemRev
        if let ts = updatedAtMs {
            draft.items[itemIdx].updatedAtMs = ts
        }
        draft.canvas?.zones[srcIdx].revision = nextSrcRev
        draft.canvas?.zones[dstIdx].revision = nextDstRev
        self = draft

        return SpaceCanvasItemPlacement(
            zoneId: targetZoneId,
            localPosition: local,
            worldPosition: world,
            itemRevision: nextItemRev
        )
    }

    @discardableResult
    mutating func extractItemFromZone(
        itemId: String,
        sourceZoneId: String,
        targetWorldOrigin: SpaceCanvasPoint? = nil,
        updatedAtMs: Int64? = nil
    ) throws -> SpaceCanvasItemPlacement {
        var draft = self
        try draft.validateCanvasForMutation()
        guard let srcIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == sourceZoneId }),
              let sourceZone = draft.canvas?.zones[srcIdx] else {
            throw SpaceCanvasError.zoneNotFound(sourceZoneId)
        }
        guard let itemIdx = draft.items.firstIndex(where: { $0.itemId == itemId }) else {
            throw SpaceCanvasError.itemNotFound(itemId)
        }

        let item = draft.items[itemIdx]
        guard item.spaceId == draft.space.spaceId else {
            throw SpaceCanvasError.invalidCanvas("cross-space item")
        }
        guard !item.deleted else {
            throw SpaceCanvasError.itemDeleted(itemId)
        }
        guard let actualZoneId = item.zoneId else {
            throw SpaceCanvasError.itemNotInZone(itemId)
        }
        guard actualZoneId == sourceZoneId else {
            throw SpaceCanvasError.zoneMembershipMismatch(expected: sourceZoneId, actual: actualZoneId)
        }
        guard let currentWorld = draft.worldPosition(for: item) else {
            throw SpaceCanvasError.invalidGeometry("invalid current position")
        }
        let newWorld: SpaceBoardPosition
        if let targetWorldOrigin {
            guard targetWorldOrigin.isValidCanvasPoint else {
                throw SpaceCanvasError.invalidGeometry("invalid target origin")
            }
            let pos = SpaceBoardPosition(
                x: targetWorldOrigin.x,
                y: targetWorldOrigin.y,
                width: currentWorld.width,
                height: currentWorld.height,
                zIndex: currentWorld.zIndex
            )
            guard pos.isValidCanvasFrame else {
                throw SpaceCanvasError.invalidGeometry("invalid target position")
            }
            newWorld = pos
        } else {
            newWorld = currentWorld
        }

        let nextItemRev = try Self.checkedIncrement(item.revision)
        let nextSrcRev = try Self.checkedIncrement(sourceZone.revision)

        draft.items[itemIdx].zoneId = nil
        draft.items[itemIdx].boardPosition = newWorld
        draft.items[itemIdx].revision = nextItemRev
        if let ts = updatedAtMs {
            draft.items[itemIdx].updatedAtMs = ts
        }
        draft.canvas?.zones[srcIdx].revision = nextSrcRev
        self = draft

        return SpaceCanvasItemPlacement(
            zoneId: nil,
            localPosition: newWorld,
            worldPosition: newWorld,
            itemRevision: nextItemRev
        )
    }

    @discardableResult
    mutating func moveCanvasItem(
        itemId: String,
        targetWorldOrigin: SpaceCanvasPoint,
        updatedAtMs: Int64? = nil
    ) throws -> SpaceCanvasItemPlacement {
        var draft = self
        try draft.validateCanvasForMutation()
        guard targetWorldOrigin.isValidCanvasPoint else {
            throw SpaceCanvasError.invalidGeometry("invalid target origin")
        }
        guard let itemIdx = draft.items.firstIndex(where: { $0.itemId == itemId }) else {
            throw SpaceCanvasError.itemNotFound(itemId)
        }

        let item = draft.items[itemIdx]
        guard item.spaceId == draft.space.spaceId else {
            throw SpaceCanvasError.invalidCanvas("cross-space item")
        }
        guard !item.deleted else {
            throw SpaceCanvasError.itemDeleted(itemId)
        }
        guard let oldPos = item.boardPosition, oldPos.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("item has no valid board position")
        }
        let nextItemRev = try Self.checkedIncrement(item.revision)

        if let zoneId = item.zoneId {
            guard let zoneIdx = draft.canvas?.zones.firstIndex(where: { $0.zoneId == zoneId }),
                  let zone = draft.canvas?.zones[zoneIdx] else {
                throw SpaceCanvasError.zoneNotFound(zoneId)
            }
            let (local, world) = try Self.toLocalPosition(worldOrigin: targetWorldOrigin, template: oldPos, zone: zone)
            let nextZoneRev = try Self.checkedIncrement(zone.revision)

            draft.items[itemIdx].boardPosition = local
            draft.items[itemIdx].revision = nextItemRev
            if let ts = updatedAtMs {
                draft.items[itemIdx].updatedAtMs = ts
            }
            draft.canvas?.zones[zoneIdx].revision = nextZoneRev
            self = draft

            return SpaceCanvasItemPlacement(
                zoneId: zoneId,
                localPosition: local,
                worldPosition: world,
                itemRevision: nextItemRev
            )
        } else {
            let world = SpaceBoardPosition(
                x: targetWorldOrigin.x,
                y: targetWorldOrigin.y,
                width: oldPos.width,
                height: oldPos.height,
                zIndex: oldPos.zIndex
            )
            guard world.isValidCanvasFrame else {
                throw SpaceCanvasError.invalidGeometry("invalid target position")
            }

            draft.items[itemIdx].boardPosition = world
            draft.items[itemIdx].revision = nextItemRev
            if let ts = updatedAtMs {
                draft.items[itemIdx].updatedAtMs = ts
            }
            self = draft

            return SpaceCanvasItemPlacement(
                zoneId: nil,
                localPosition: world,
                worldPosition: world,
                itemRevision: nextItemRev
            )
        }
    }

    private func validateCanvasForMutation() throws {
        do {
            try validateCanvas()
        } catch SharedSpaceStoreError.unsupportedSchemaVersion(let version) {
            throw SpaceCanvasError.unsupportedCanvasVersion(version)
        } catch SharedSpaceStoreError.corruptMetadata(let message) {
            throw SpaceCanvasError.invalidCanvas(message)
        } catch {
            throw SpaceCanvasError.invalidCanvas("invalid canvas state")
        }
    }

    private static func checkedIncrement(_ value: UInt64) throws -> UInt64 {
        let (next, overflow) = value.addingReportingOverflow(1)
        if overflow {
            throw SpaceCanvasError.revisionOverflow
        }
        return next
    }

    private static func translated(_ position: SpaceBoardPosition, by zone: SpaceCanvasZone) -> SpaceBoardPosition? {
        guard position.isValidCanvasFrame else { return nil }
        let world = SpaceBoardPosition(
            x: position.x + zone.boardPosition.x,
            y: position.y + zone.boardPosition.y,
            width: position.width,
            height: position.height,
            zIndex: position.zIndex
        )
        return world.isValidCanvasFrame ? world : nil
    }

    private static func toLocalPosition(
        worldOrigin: SpaceCanvasPoint,
        template: SpaceBoardPosition,
        zone: SpaceCanvasZone
    ) throws -> (local: SpaceBoardPosition, world: SpaceBoardPosition) {
        guard worldOrigin.isValidCanvasPoint && template.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("invalid coordinates")
        }
        let local = SpaceBoardPosition(
            x: worldOrigin.x - zone.boardPosition.x,
            y: worldOrigin.y - zone.boardPosition.y,
            width: template.width,
            height: template.height,
            zIndex: template.zIndex
        )
        guard local.isValidCanvasFrame else {
            throw SpaceCanvasError.invalidGeometry("zone-relative position overflow")
        }
        guard let world = translated(local, by: zone) else {
            throw SpaceCanvasError.invalidGeometry("world position overflow")
        }
        return (local, world)
    }
}

enum SharedSpaceStoreError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidSpaceIdentifier(String)
    case corruptMetadata(String)
    case ioFailed(String)
}

/// Crash-safe local persistence for Shared Spaces.
/// Keeps private local file bindings strictly isolated in `bindings/<space_id>.json`,
/// separate from shared catalog snapshots in `spaces/<space_id>.json`.
final class SharedSpaceStore: @unchecked Sendable {
    let rootDirectory: URL
    private let spacesDirectory: URL
    private let bindingsDirectory: URL
    private let metaURL: URL
    private let tombstonesURL: URL
    // Serializes access checks and catalog mutations across controllers sharing this store.
    // Always acquire this before the private file I/O lock.
    let catalogLock = NSLock()
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directoryURL: URL? = nil) throws {
        let base: URL
        if let directoryURL {
            base = directoryURL
        } else {
            base = try SecureFiles.applicationSupportDirectory()
                .appendingPathComponent("spaces", isDirectory: true)
        }
        self.rootDirectory = base
        self.spacesDirectory = base.appendingPathComponent("spaces", isDirectory: true)
        self.bindingsDirectory = base.appendingPathComponent("bindings", isDirectory: true)
        self.metaURL = base.appendingPathComponent("store-meta.json", isDirectory: false)
        self.tombstonesURL = base.appendingPathComponent("tombstones.json", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()

        try prepareLocked()
    }

    static func defaultDirectoryURL() throws -> URL {
        try SecureFiles.applicationSupportDirectory()
            .appendingPathComponent("spaces", isDirectory: true)
    }

    func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
    }

    private func prepareLocked() throws {
        try SecureFiles.ensurePrivateDirectory(rootDirectory)
        try SecureFiles.ensurePrivateDirectory(spacesDirectory)
        try SecureFiles.ensurePrivateDirectory(bindingsDirectory)

        cleanupTempFiles(in: rootDirectory)
        cleanupTempFiles(in: spacesDirectory)
        cleanupTempFiles(in: bindingsDirectory)

        let fm = FileManager.default
        if fm.fileExists(atPath: metaURL.path) {
            let data = try Data(contentsOf: metaURL)
            let meta: SharedSpaceStoreMeta
            do {
                meta = try decoder.decode(SharedSpaceStoreMeta.self, from: data)
            } catch {
                throw SharedSpaceStoreError.corruptMetadata(error.localizedDescription)
            }
            guard meta.schemaVersion == SharedSpaceLimits.current.schemaVersion else {
                throw SharedSpaceStoreError.unsupportedSchemaVersion(meta.schemaVersion)
            }
        } else {
            let meta = SharedSpaceStoreMeta(
                schemaVersion: SharedSpaceLimits.current.schemaVersion,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            try writeJSONAtomic(meta, to: metaURL)
        }
    }

    func schemaVersion() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let data = try Data(contentsOf: metaURL)
        let meta = try decoder.decode(SharedSpaceStoreMeta.self, from: data)
        return meta.schemaVersion
    }

    func saveSpaceDocument(_ document: SharedSpaceDocument) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = try spaceFileURL(for: document.space.spaceId)
        try document.validateCanvas()
        try writeJSONAtomic(document, to: url)
    }

    /// Compare the entire authorized snapshot under the write lock. Membership and
    /// local metadata can change without advancing the catalog revision.
    func saveArrangedDocument(_ document: SharedSpaceDocument, replacing original: SharedSpaceDocument) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = try spaceFileURL(for: original.space.spaceId)
        guard document.space.spaceId == original.space.spaceId,
              try decoder.decode(SharedSpaceDocument.self, from: Data(contentsOf: url)) == original else {
            throw SpaceCanvasError.invalidCanvas("catalog changed during arrangement")
        }
        try document.validateCanvas()
        try writeJSONAtomic(document, to: url)
    }

    func loadSpaceDocument(spaceId: String) throws -> SharedSpaceDocument? {
        lock.lock()
        defer { lock.unlock() }
        let url = try spaceFileURL(for: spaceId)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        let document = try decoder.decode(SharedSpaceDocument.self, from: data)
        try document.validateCanvas()
        return document
    }

    func listSpaceDocuments() throws -> [SharedSpaceDocument] {
        lock.lock()
        defer { lock.unlock() }
        let urls = try FileManager.default.contentsOfDirectory(
            at: spacesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var result: [SharedSpaceDocument] = []
        for url in urls where url.pathExtension == "json" && !url.lastPathComponent.contains(".tmp.") {
            let data = try Data(contentsOf: url)
            if let doc = try? decoder.decode(SharedSpaceDocument.self, from: data),
               (try? doc.validateCanvas()) != nil {
                result.append(doc)
            }
        }
        return result.sorted { $0.space.createdAtMs > $1.space.createdAtMs }
    }

    // Only a local binding can nominate a managed file for deletion. A peer's
    // display name or relative path is never used to construct a filesystem path.
    private func managedPathsLocked(spaceId: String, itemId: String? = nil) throws -> Set<String> {
        let url = try bindingsFileURL(for: spaceId)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let bindings = try decoder.decode([SpaceLocalFileBinding].self, from: Data(contentsOf: url))
        let folder = rootDirectory.appendingPathComponent("snapshots", isDirectory: true).standardizedFileURL
        return Set(bindings.compactMap { binding in
            guard binding.spaceId == spaceId, itemId == nil || binding.itemId == itemId else { return nil }
            let file = URL(fileURLWithPath: binding.localPath).standardizedFileURL
            return file.deletingLastPathComponent().path == folder.path ? file.path : nil
        })
    }

    private func releaseUnreferencedLocked(_ candidates: Set<String>) throws {
        guard !candidates.isEmpty else { return }
        var unused = candidates
        let urls = try FileManager.default.contentsOfDirectory(at: bindingsDirectory, includingPropertiesForKeys: nil)
        for url in urls where url.pathExtension == "json" && !url.lastPathComponent.contains(".tmp.") {
            let bindings = try decoder.decode([SpaceLocalFileBinding].self, from: Data(contentsOf: url))
            let matches = bindings.filter { unused.contains(URL(fileURLWithPath: $0.localPath).standardizedFileURL.path) }
            guard !matches.isEmpty else { continue }
            let docURL = try spaceFileURL(for: url.deletingPathExtension().lastPathComponent)
            let doc = try decoder.decode(SharedSpaceDocument.self, from: Data(contentsOf: docURL))
            let deleted = Set(doc.items.filter(\.deleted).map(\.itemId))
            // Unknown items may be in the middle of publication. Keep them.
            for binding in matches where !deleted.contains(binding.itemId) {
                unused.remove(URL(fileURLWithPath: binding.localPath).standardizedFileURL.path)
            }
        }
        if unused.isEmpty { return }
        let snapshots = try SharedSpaceSnapshotStore(directoryURL: rootDirectory.appendingPathComponent("snapshots", isDirectory: true))
        for path in unused {
            try snapshots.release(URL(fileURLWithPath: path).lastPathComponent, remainingReferences: 0)
        }
    }

    func releaseDeletedSnapshot(spaceId: String, itemId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try releaseUnreferencedLocked(managedPathsLocked(spaceId: spaceId, itemId: itemId))
    }

    func deleteSpaceDocument(spaceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let docURL = try spaceFileURL(for: spaceId)
        let bindingsURL = try bindingsFileURL(for: spaceId)
        let candidates = try? managedPathsLocked(spaceId: spaceId)
        for url in [docURL, bindingsURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        if let candidates { try? releaseUnreferencedLocked(candidates) }
    }

    func saveLocalBindings(_ bindings: [SpaceLocalFileBinding], spaceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = try bindingsFileURL(for: spaceId)
        try writeJSONAtomic(bindings, to: url)
    }

    func loadLocalBindings(spaceId: String) throws -> [SpaceLocalFileBinding] {
        lock.lock()
        defer { lock.unlock() }
        let url = try bindingsFileURL(for: spaceId)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        let data = try Data(contentsOf: url)
        return try decoder.decode([SpaceLocalFileBinding].self, from: data)
    }

    func recordTombstone(_ tombstone: SpaceClosedTombstone) throws {
        lock.lock()
        defer { lock.unlock() }
        var current = try loadTombstonesLocked()
        if let idx = current.firstIndex(where: { $0.spaceId == tombstone.spaceId }) {
            current[idx] = tombstone
        } else {
            current.append(tombstone)
        }
        try writeJSONAtomic(current, to: tombstonesURL)
    }

    func loadTombstones() throws -> [SpaceClosedTombstone] {
        lock.lock()
        defer { lock.unlock() }
        return try loadTombstonesLocked()
    }

    func isClosedSpace(spaceId: String) throws -> Bool {
        try loadTombstones().contains { $0.spaceId == spaceId }
    }

    private func loadTombstonesLocked() throws -> [SpaceClosedTombstone] {
        guard FileManager.default.fileExists(atPath: tombstonesURL.path) else {
            return []
        }
        let data = try Data(contentsOf: tombstonesURL)
        return try decoder.decode([SpaceClosedTombstone].self, from: data)
    }

    private func spaceFileURL(for spaceId: String) throws -> URL {
        try validateSafeSpaceFileStem(spaceId)
        return spacesDirectory.appendingPathComponent("\(spaceId).json", isDirectory: false)
    }

    private func bindingsFileURL(for spaceId: String) throws -> URL {
        try validateSafeSpaceFileStem(spaceId)
        return bindingsDirectory.appendingPathComponent("\(spaceId).json", isDirectory: false)
    }

    private func validateSafeSpaceFileStem(_ spaceId: String) throws {
        do {
            try SharedSpaceValidator.validateIdentifier(spaceId, field: "space_id")
        } catch {
            throw SharedSpaceStoreError.invalidSpaceIdentifier(spaceId)
        }
        if spaceId.contains("/") || spaceId.contains("\\") || spaceId == "." || spaceId == ".." || spaceId.contains("..") {
            throw SharedSpaceStoreError.invalidSpaceIdentifier(spaceId)
        }
    }

    private func cleanupTempFiles(in directory: URL) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where url.lastPathComponent.contains(".tmp.") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func writeJSONAtomic<T: Encodable>(_ value: T, to destinationURL: URL) throws {
        let parent = destinationURL.deletingLastPathComponent()
        try SecureFiles.ensurePrivateDirectory(parent)

        let data = try encoder.encode(value)
        let tempURL = parent.appendingPathComponent(
            "\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString.lowercased())",
            isDirectory: false
        )

        do {
            try SecureFiles.createPrivateFile(at: tempURL, contents: data)
            let handle = try FileHandle(forUpdating: tempURL)
            try handle.synchronize()
            try handle.close()

            if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
                let code = errno
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw SharedSpaceStoreError.ioFailed(error.localizedDescription)
        }
    }
}
