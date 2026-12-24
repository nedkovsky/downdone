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
            guard !zone.zoneId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, origins[zone.zoneId] == nil,
                  !zone.authorDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, zone.revision > 0,
                  !zone.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  zone.title.utf8.count <= SharedSpaceLimits.current.maxTitleBytes,
                  zone.boardPosition.isValidCanvasFrame else {
                throw SharedSpaceStoreError.corruptMetadata("Invalid canvas zone")
            }
            origins[zone.zoneId] = zone.boardPosition
        }
        for item in items {
            if let id = item.zoneId {
                guard let origin = origins[id], let position = item.boardPosition,
                      (origin.x + position.x).isFinite, (origin.y + position.y).isFinite else {
                    throw SharedSpaceStoreError.corruptMetadata("Invalid zone membership")
                }
            }
            if let position = item.boardPosition, !position.isValidCanvasFrame {
                throw SharedSpaceStoreError.corruptMetadata("Invalid item position")
            }
        }
    }

    func worldPosition(for item: SpaceItem) -> SpaceBoardPosition? {
        guard let local = item.boardPosition, local.isValidCanvasFrame else { return nil }
        guard let id = item.zoneId else { return local }
        guard let origin = canvas?.zones.first(where: { $0.zoneId == id })?.boardPosition else { return nil }
        let world = SpaceBoardPosition(x: origin.x + local.x, y: origin.y + local.y,
                                       width: local.width, height: local.height, zIndex: local.zIndex)
        return world.isValidCanvasFrame ? world : nil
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

    func deleteSpaceDocument(spaceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let docURL = try spaceFileURL(for: spaceId)
        let bindingsURL = try bindingsFileURL(for: spaceId)
        for url in [docURL, bindingsURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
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
