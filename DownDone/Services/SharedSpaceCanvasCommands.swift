import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Geometry returned by Fit. Values use shared canvas/world units and never include camera state.
struct SharedSpaceCanvasBounds: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct SharedSpaceCanvasPlacement: Codable, Equatable, Sendable {
    let entityId: String
    let entityKind: String
    let position: SpaceBoardPosition
}

struct SharedSpaceCanvasArrangePlan: Codable, Equatable, Sendable {
    let baseCatalogRevision: UInt64
    let placements: [SharedSpaceCanvasPlacement]

    enum CodingKeys: String, CodingKey {
        case baseCatalogRevision = "base_catalog_revision"
        case placements
    }
}

enum SharedSpaceImportCommand: Sendable {
    /// URLs are transient inputs. Reading them happens only after the user invokes this command.
    case files([URL])
    case text(String, title: String)
    case link(String, title: String?)
    /// Image bytes are supplied by an explicit user action and copied into managed storage.
    case image(Data, fileExtension: String)
}

struct SharedSpaceImportPlacement: Sendable {
    let command: SharedSpaceImportCommand
    let point: SpaceCanvasPoint
}

enum SharedSpaceCanvasCommands {
    static let arrangeColumns = 4
    static let arrangeGap = 24.0
    static let arrangeOrigin = SpaceCanvasPoint(x: 40, y: 40)
    static let batchImportOffset = 24.0

    /// Converts a screen-local point to shared coordinates using the caller's local camera.
    /// Camera scale is intentionally not stored in the document.
    static func canvasPoint(screenX: Double, screenY: Double, cameraX: Double, cameraY: Double,
                            scale: Double) -> SpaceCanvasPoint? {
        guard screenX.isFinite, screenY.isFinite, cameraX.isFinite, cameraY.isFinite,
              scale.isFinite, scale > 0 else { return nil }
        let point = SpaceCanvasPoint(x: cameraX + screenX / scale, y: cameraY + screenY / scale)
        return point.isValidCanvasPoint ? point : nil
    }

    /// Batch paste/drop placement is deterministic and independent of the local camera.
    static func batchPoints(at point: SpaceCanvasPoint, count: Int) -> [SpaceCanvasPoint] {
        guard point.isValidCanvasPoint, count > 0 else { return [] }
        return (0..<count).map { index in
            let offset = Double(index) * batchImportOffset
            return SpaceCanvasPoint(x: point.x + offset, y: point.y + offset)
        }
    }

    static func importPlacements(for command: SharedSpaceImportCommand, at point: SpaceCanvasPoint) -> [SharedSpaceImportPlacement] {
        let count: Int
        switch command {
        case .files(let urls): count = urls.count
        default: count = 1
        }
        return batchPoints(at: point, count: count).enumerated().map { index, position in
            let entry: SharedSpaceImportCommand
            if case .files(let urls) = command { entry = .files([urls[index]]) }
            else { entry = command }
            return SharedSpaceImportPlacement(command: entry, point: position)
        }
    }

    /// Bounds include active standalone items, all zones, and zone children whose frames extend outside.
    static func fitBounds(for document: SharedSpaceDocument) -> SharedSpaceCanvasBounds? {
        var frames: [SpaceBoardPosition] = []
        for zone in document.canvas?.zones ?? [] where zone.boardPosition.isValidCanvasFrame {
            frames.append(zone.boardPosition)
        }
        for item in document.items where !item.deleted {
            guard let frame = document.worldPosition(for: item), frame.isValidCanvasFrame else { continue }
            frames.append(frame)
        }
        guard let first = frames.first else { return nil }
        let minX = frames.reduce(first.x) { min($0, $1.x) }
        let minY = frames.reduce(first.y) { min($0, $1.y) }
        let maxX = frames.reduce(first.x + first.width) { max($0, $1.x + $1.width) }
        let maxY = frames.reduce(first.y + first.height) { max($0, $1.y + $1.height) }
        guard [minX, minY, maxX, maxY].allSatisfy(\.isFinite), maxX > minX, maxY > minY else { return nil }
        return SharedSpaceCanvasBounds(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Explicit Arrange plan. Children remain local to their zones. Existing z-index values are preserved.
    static func arrangePlan(for document: SharedSpaceDocument) -> SharedSpaceCanvasArrangePlan {
        enum Entity {
            case item(SpaceItem)
            case zone(SpaceCanvasZone)
            var id: String { switch self { case .item(let item): item.itemId; case .zone(let zone): zone.zoneId } }
            var kindOrder: Int { if case .item = self { 0 } else { 1 } }
            var frame: SpaceBoardPosition { switch self { case .item(let item): item.boardPosition!; case .zone(let zone): zone.boardPosition } }
        }
        var entities: [Entity] = document.items.compactMap { item in
            guard !item.deleted, item.zoneId == nil, let frame = item.boardPosition, frame.isValidCanvasFrame else { return nil }
            return .item(item)
        }
        entities += (document.canvas?.zones ?? []).filter { $0.boardPosition.isValidCanvasFrame }.map(Entity.zone)
        entities.sort {
            if $0.frame.zIndex != $1.frame.zIndex { return $0.frame.zIndex < $1.frame.zIndex }
            let left = Array($0.id.utf8), right = Array($1.id.utf8)
            if left != right { return left.lexicographicallyPrecedes(right) }
            return $0.kindOrder < $1.kindOrder
        }
        let cellWidth = entities.map { $0.frame.width }.max() ?? 0
        let cellHeight = entities.map { $0.frame.height }.max() ?? 0
        return SharedSpaceCanvasArrangePlan(baseCatalogRevision: document.space.catalogRevision,
                                            placements: entities.enumerated().map { index, entity in
            let col = index % arrangeColumns, row = index / arrangeColumns
            let frame = entity.frame
            return SharedSpaceCanvasPlacement(
                entityId: entity.id,
                entityKind: entity.kindOrder == 0 ? "item" : "zone",
                position: SpaceBoardPosition(
                    x: arrangeOrigin.x + Double(col) * (cellWidth + arrangeGap),
                    y: arrangeOrigin.y + Double(row) * (cellHeight + arrangeGap),
                    width: frame.width, height: frame.height, zIndex: frame.zIndex
                )
            )
        })
    }

    /// Applies an explicit shared Arrange plan to a draft document. Caller must authorize and persist it.
    static func applyingArrange(_ plan: SharedSpaceCanvasArrangePlan, to source: SharedSpaceDocument) throws -> SharedSpaceDocument {
        let canonical = arrangePlan(for: source)
        guard canonical.baseCatalogRevision == plan.baseCatalogRevision,
              canonical.placements == plan.placements else {
            throw SpaceCanvasError.invalidCanvas("stale or non-canonical arrange plan")
        }
        var draft = source
        let itemIndexById = draft.items.indices.reduce(into: [String: Int]()) { result, index in
            if result[draft.items[index].itemId] == nil { result[draft.items[index].itemId] = index }
        }
        let zoneIndexById = (draft.canvas?.zones ?? []).indices.reduce(into: [String: Int]()) { result, index in
            let id = draft.canvas?.zones[index].zoneId ?? ""
            if result[id] == nil { result[id] = index }
        }
        for placement in plan.placements {
            guard placement.position.isValidCanvasFrame else { throw SpaceCanvasError.invalidGeometry("invalid arrange frame") }
            if placement.entityKind == "item" {
                guard let index = itemIndexById[placement.entityId], !draft.items[index].deleted, draft.items[index].zoneId == nil else {
                    throw SpaceCanvasError.itemNotFound(placement.entityId)
                }
                guard draft.items[index].revision < UInt64.max else { throw SpaceCanvasError.revisionOverflow }
                draft.items[index].boardPosition = placement.position
                draft.items[index].revision += 1
            } else if placement.entityKind == "zone" {
                guard let index = zoneIndexById[placement.entityId] else {
                    throw SpaceCanvasError.zoneNotFound(placement.entityId)
                }
                guard let revision = draft.canvas?.zones[index].revision, revision < UInt64.max else {
                    throw SpaceCanvasError.revisionOverflow
                }
                draft.canvas?.zones[index].boardPosition = placement.position
                draft.canvas?.zones[index].revision = revision + 1
            } else {
                throw SpaceCanvasError.invalidCanvas("unknown arrange entity kind")
            }
        }
        guard draft.space.catalogRevision < UInt64.max else { throw SpaceCanvasError.revisionOverflow }
        draft.space.catalogRevision += 1
        try draft.validateCanvas()
        return draft
    }
}

/// Stores imported image bytes in a private managed directory. Source files are never moved or deleted.
final class SharedSpaceSnapshotStore: @unchecked Sendable {
    let directoryURL: URL
    private let lock = NSLock()

    init(directoryURL: URL) throws {
        self.directoryURL = directoryURL.standardizedFileURL
        let existing = try? self.directoryURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard existing?.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
        try FileManager.default.createDirectory(at: self.directoryURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directoryURL.path)
    }

    /// Writes a self-contained copy and returns its opaque relative reference.
    func retainImage(_ data: Data, fileExtension: String = "png") throws -> String {
        guard let type = UTType(filenameExtension: fileExtension), type.conforms(to: .image),
              let ext = type.preferredFilenameExtension,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let actual = CGImageSourceGetType(source), actual as String == type.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 32
              ] as CFDictionary) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let reference = "snap-\(UUID().uuidString.lowercased()).\(ext.lowercased())"
        let destination = directoryURL.appendingPathComponent(reference, isDirectory: false)
        lock.lock(); defer { lock.unlock() }
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUnlessOpen])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return reference
    }

    /// Removes a managed snapshot only after the caller confirms no live catalog references remain.
    func release(_ reference: String, remainingReferences: Int) throws {
        guard remainingReferences == 0 else { return }
        guard reference.range(of: #"^snap-[a-f0-9-]{36}\.[a-z0-9]{1,8}$"#, options: .regularExpression) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let target = directoryURL.appendingPathComponent(reference, isDirectory: false).standardizedFileURL
        guard target.deletingLastPathComponent() == directoryURL else { throw CocoaError(.fileReadInvalidFileName) }
        lock.lock(); defer { lock.unlock() }
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return }
        guard unlink(target.path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
