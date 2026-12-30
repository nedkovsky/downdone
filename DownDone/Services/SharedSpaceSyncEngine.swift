import Foundation

struct SharedSpaceCreateItemPayload: Codable, Equatable, Sendable {
    let item: SpaceItem
}

struct SharedSpaceUpdateNotePayload: Codable, Equatable, Sendable {
    let noteText: String

    enum CodingKeys: String, CodingKey {
        case noteText = "note_text"
    }
}

struct SharedSpaceUpdateLinkPayload: Codable, Equatable, Sendable {
    let linkURL: String
    let title: String?

    enum CodingKeys: String, CodingKey {
        case linkURL = "link_url"
        case title
    }
}

struct SharedSpaceMoveItemPayload: Codable, Equatable, Sendable {
    let parentFolderId: String?
    let boardPosition: SpaceBoardPosition?

    enum CodingKeys: String, CodingKey {
        case parentFolderId = "parent_folder_id"
        case boardPosition = "board_position"
    }
}

struct SharedSpaceRenameItemPayload: Codable, Equatable, Sendable {
    let title: String
}

struct SharedSpaceUpdateFileStatePayload: Codable, Equatable, Sendable {
    let availability: SpaceFileAvailability
}

struct SharedSpaceUpdateFileVersionPayload: Codable, Equatable, Sendable {
    let sizeBytes: UInt64
    let contentVersion: String
    let sha256Hex: String?

    enum CodingKeys: String, CodingKey {
        case sizeBytes = "size_bytes"
        case contentVersion = "content_version"
        case sha256Hex = "sha256_hex"
    }
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private func rejectUnknownKeys(in decoder: Decoder, allowed: Set<String>, context: String) throws {
    let container = try decoder.container(keyedBy: AnyCodingKey.self)
    for key in container.allKeys where !allowed.contains(key.stringValue) {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: decoder.codingPath + [key],
                debugDescription: "unknown field '\(key.stringValue)' in \(context)"
            )
        )
    }
}

private func decodeStrictBoardPosition<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K,
    context: String
) throws -> SpaceBoardPosition {
    let nested = try container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)
    let allowed: Set<String> = ["x", "y", "width", "height", "z_index"]
    for nestedKey in nested.allKeys where !allowed.contains(nestedKey.stringValue) {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: nested.codingPath + [nestedKey],
                debugDescription: "unknown field '\(nestedKey.stringValue)' in \(context)"
            )
        )
    }
    return try container.decode(SpaceBoardPosition.self, forKey: key)
}

private func decodeStrictCanvasPoint<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K,
    context: String
) throws -> SpaceCanvasPoint {
    let nested = try container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)
    let allowed: Set<String> = ["x", "y"]
    for nestedKey in nested.allKeys where !allowed.contains(nestedKey.stringValue) {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: nested.codingPath + [nestedKey],
                debugDescription: "unknown field '\(nestedKey.stringValue)' in \(context)"
            )
        )
    }
    return try container.decode(SpaceCanvasPoint.self, forKey: key)
}

private func decodeOptionalStrictCanvasPoint<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K,
    context: String
) throws -> SpaceCanvasPoint? {
    guard container.contains(key), !(try container.decodeNil(forKey: key)) else {
        return nil
    }
    return try decodeStrictCanvasPoint(from: container, forKey: key, context: context)
}

struct SharedSpaceCreateZonePayload: Codable, Equatable, Sendable {
    let zoneId: String
    let title: String
    let boardPosition: SpaceBoardPosition

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case title
        case boardPosition = "board_position"
    }

    init(zoneId: String, title: String, boardPosition: SpaceBoardPosition) {
        self.zoneId = zoneId
        self.title = title
        self.boardPosition = boardPosition
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(in: decoder, allowed: ["zone_id", "title", "board_position"], context: "create_zone")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.zoneId = try container.decode(String.self, forKey: .zoneId)
        self.title = try container.decode(String.self, forKey: .title)
        self.boardPosition = try decodeStrictBoardPosition(from: container, forKey: .boardPosition, context: "create_zone.board_position")
    }
}

struct SharedSpaceRenameZonePayload: Codable, Equatable, Sendable {
    let zoneId: String
    let baseZoneRevision: UInt64
    let title: String

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case baseZoneRevision = "base_zone_revision"
        case title
    }

    init(zoneId: String, baseZoneRevision: UInt64, title: String) {
        self.zoneId = zoneId
        self.baseZoneRevision = baseZoneRevision
        self.title = title
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(in: decoder, allowed: ["zone_id", "base_zone_revision", "title"], context: "rename_zone")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.zoneId = try container.decode(String.self, forKey: .zoneId)
        self.baseZoneRevision = try container.decode(UInt64.self, forKey: .baseZoneRevision)
        self.title = try container.decode(String.self, forKey: .title)
    }
}

struct SharedSpaceMoveZonePayload: Codable, Equatable, Sendable {
    let zoneId: String
    let baseZoneRevision: UInt64
    let worldOrigin: SpaceCanvasPoint

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case baseZoneRevision = "base_zone_revision"
        case worldOrigin = "world_origin"
    }

    init(zoneId: String, baseZoneRevision: UInt64, worldOrigin: SpaceCanvasPoint) {
        self.zoneId = zoneId
        self.baseZoneRevision = baseZoneRevision
        self.worldOrigin = worldOrigin
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(in: decoder, allowed: ["zone_id", "base_zone_revision", "world_origin"], context: "move_zone")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.zoneId = try container.decode(String.self, forKey: .zoneId)
        self.baseZoneRevision = try container.decode(UInt64.self, forKey: .baseZoneRevision)
        self.worldOrigin = try decodeStrictCanvasPoint(from: container, forKey: .worldOrigin, context: "move_zone.world_origin")
    }
}

struct SharedSpaceDissolveZonePayload: Codable, Equatable, Sendable {
    let zoneId: String
    let baseZoneRevision: UInt64

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case baseZoneRevision = "base_zone_revision"
    }

    init(zoneId: String, baseZoneRevision: UInt64) {
        self.zoneId = zoneId
        self.baseZoneRevision = baseZoneRevision
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(in: decoder, allowed: ["zone_id", "base_zone_revision"], context: "dissolve_zone")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.zoneId = try container.decode(String.self, forKey: .zoneId)
        self.baseZoneRevision = try container.decode(UInt64.self, forKey: .baseZoneRevision)
    }
}

struct SharedSpacePutItemInZonePayload: Codable, Equatable, Sendable {
    let targetZoneId: String
    let baseTargetZoneRevision: UInt64
    let targetWorldOrigin: SpaceCanvasPoint?

    enum CodingKeys: String, CodingKey {
        case targetZoneId = "target_zone_id"
        case baseTargetZoneRevision = "base_target_zone_revision"
        case targetWorldOrigin = "target_world_origin"
    }

    init(targetZoneId: String, baseTargetZoneRevision: UInt64, targetWorldOrigin: SpaceCanvasPoint?) {
        self.targetZoneId = targetZoneId
        self.baseTargetZoneRevision = baseTargetZoneRevision
        self.targetWorldOrigin = targetWorldOrigin
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(
            in: decoder,
            allowed: ["target_zone_id", "base_target_zone_revision", "target_world_origin"],
            context: "put_item_in_zone"
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.targetZoneId = try container.decode(String.self, forKey: .targetZoneId)
        self.baseTargetZoneRevision = try container.decode(UInt64.self, forKey: .baseTargetZoneRevision)
        self.targetWorldOrigin = try decodeOptionalStrictCanvasPoint(
            from: container,
            forKey: .targetWorldOrigin,
            context: "put_item_in_zone.target_world_origin"
        )
    }
}

struct SharedSpaceTransferItemZonePayload: Codable, Equatable, Sendable {
    let sourceZoneId: String
    let baseSourceZoneRevision: UInt64
    let targetZoneId: String
    let baseTargetZoneRevision: UInt64
    let targetWorldOrigin: SpaceCanvasPoint?

    enum CodingKeys: String, CodingKey {
        case sourceZoneId = "source_zone_id"
        case baseSourceZoneRevision = "base_source_zone_revision"
        case targetZoneId = "target_zone_id"
        case baseTargetZoneRevision = "base_target_zone_revision"
        case targetWorldOrigin = "target_world_origin"
    }

    init(
        sourceZoneId: String,
        baseSourceZoneRevision: UInt64,
        targetZoneId: String,
        baseTargetZoneRevision: UInt64,
        targetWorldOrigin: SpaceCanvasPoint?
    ) {
        self.sourceZoneId = sourceZoneId
        self.baseSourceZoneRevision = baseSourceZoneRevision
        self.targetZoneId = targetZoneId
        self.baseTargetZoneRevision = baseTargetZoneRevision
        self.targetWorldOrigin = targetWorldOrigin
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(
            in: decoder,
            allowed: [
                "source_zone_id",
                "base_source_zone_revision",
                "target_zone_id",
                "base_target_zone_revision",
                "target_world_origin",
            ],
            context: "transfer_item_zone"
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sourceZoneId = try container.decode(String.self, forKey: .sourceZoneId)
        self.baseSourceZoneRevision = try container.decode(UInt64.self, forKey: .baseSourceZoneRevision)
        self.targetZoneId = try container.decode(String.self, forKey: .targetZoneId)
        self.baseTargetZoneRevision = try container.decode(UInt64.self, forKey: .baseTargetZoneRevision)
        self.targetWorldOrigin = try decodeOptionalStrictCanvasPoint(
            from: container,
            forKey: .targetWorldOrigin,
            context: "transfer_item_zone.target_world_origin"
        )
    }
}

struct SharedSpaceExtractItemFromZonePayload: Codable, Equatable, Sendable {
    let sourceZoneId: String
    let baseSourceZoneRevision: UInt64
    let targetWorldOrigin: SpaceCanvasPoint?

    enum CodingKeys: String, CodingKey {
        case sourceZoneId = "source_zone_id"
        case baseSourceZoneRevision = "base_source_zone_revision"
        case targetWorldOrigin = "target_world_origin"
    }

    init(sourceZoneId: String, baseSourceZoneRevision: UInt64, targetWorldOrigin: SpaceCanvasPoint?) {
        self.sourceZoneId = sourceZoneId
        self.baseSourceZoneRevision = baseSourceZoneRevision
        self.targetWorldOrigin = targetWorldOrigin
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(
            in: decoder,
            allowed: ["source_zone_id", "base_source_zone_revision", "target_world_origin"],
            context: "extract_item_from_zone"
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sourceZoneId = try container.decode(String.self, forKey: .sourceZoneId)
        self.baseSourceZoneRevision = try container.decode(UInt64.self, forKey: .baseSourceZoneRevision)
        self.targetWorldOrigin = try decodeOptionalStrictCanvasPoint(
            from: container,
            forKey: .targetWorldOrigin,
            context: "extract_item_from_zone.target_world_origin"
        )
    }
}

struct SharedSpaceMoveCanvasItemPayload: Codable, Equatable, Sendable {
    let expectedZoneId: String?
    let baseZoneRevision: UInt64?
    let targetWorldOrigin: SpaceCanvasPoint

    enum CodingKeys: String, CodingKey {
        case expectedZoneId = "expected_zone_id"
        case baseZoneRevision = "base_zone_revision"
        case targetWorldOrigin = "target_world_origin"
    }

    init(expectedZoneId: String?, baseZoneRevision: UInt64?, targetWorldOrigin: SpaceCanvasPoint) {
        self.expectedZoneId = expectedZoneId
        self.baseZoneRevision = baseZoneRevision
        self.targetWorldOrigin = targetWorldOrigin
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(
            in: decoder,
            allowed: ["expected_zone_id", "base_zone_revision", "target_world_origin"],
            context: "move_canvas_item"
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.expectedZoneId = try container.decodeIfPresent(String.self, forKey: .expectedZoneId)
        self.baseZoneRevision = try container.decodeIfPresent(UInt64.self, forKey: .baseZoneRevision)
        self.targetWorldOrigin = try decodeStrictCanvasPoint(
            from: container,
            forKey: .targetWorldOrigin,
            context: "move_canvas_item.target_world_origin"
        )
    }
}

enum SpaceZoneCommandKind: Equatable, Sendable {
    case createZone(zoneId: String, title: String, boardPosition: SpaceBoardPosition)
    case renameZone(zoneId: String, baseZoneRevision: UInt64, title: String)
    case moveZone(zoneId: String, baseZoneRevision: UInt64, worldOrigin: SpaceCanvasPoint)
    case dissolveZone(zoneId: String, baseZoneRevision: UInt64)
    case putItemInZone(
        itemId: String,
        baseItemRevision: UInt64,
        targetZoneId: String,
        baseTargetZoneRevision: UInt64,
        targetWorldOrigin: SpaceCanvasPoint?
    )
    case transferItemZone(
        itemId: String,
        baseItemRevision: UInt64,
        sourceZoneId: String,
        baseSourceZoneRevision: UInt64,
        targetZoneId: String,
        baseTargetZoneRevision: UInt64,
        targetWorldOrigin: SpaceCanvasPoint?
    )
    case extractItemFromZone(
        itemId: String,
        baseItemRevision: UInt64,
        sourceZoneId: String,
        baseSourceZoneRevision: UInt64,
        targetWorldOrigin: SpaceCanvasPoint?
    )
    case moveCanvasItem(
        itemId: String,
        baseItemRevision: UInt64,
        expectedZoneId: String?,
        baseZoneRevision: UInt64?,
        targetWorldOrigin: SpaceCanvasPoint
    )
}

struct SpaceZoneCommand: Equatable, Sendable {
    let opId: String
    let spaceId: String
    let accessGeneration: UInt64
    let createdAtMs: Int64
    let kind: SpaceZoneCommandKind
}

struct SharedSpacePublishReport: Equatable, Sendable {
    let publishedItems: [SpaceItem]
    let createdBindings: [SpaceLocalFileBinding]
    let skippedPaths: [String]
    let totalSizeBytes: UInt64
}

enum SharedSpaceOpOutcome: Equatable, Sendable {
    case applied(sequence: UInt64, catalogRevision: UInt64)
    case duplicate(existingSequence: UInt64)
    case noteConflict(itemId: String, serverRevision: UInt64, serverText: String, rejectedDraftText: String)
    case positionConflict(itemId: String, serverRevision: UInt64, acceptedPosition: SpaceBoardPosition?)
    case versionConflict(itemId: String, serverRevision: UInt64)
    case zoneConflict(
        zoneId: String,
        serverZoneRevision: UInt64?,
        itemId: String?,
        serverItemRevision: UInt64?,
        serverItemZoneId: String?
    )
    case rejectedDeleted(itemId: String)
}

enum SharedSpaceDeltaResponse: Equatable, Sendable {
    case upToDate(catalogRevision: UInt64)
    case delta(ops: [SpaceOperation], catalogRevision: UInt64)
    case snapshotRequired(catalogRevision: UInt64)
}

enum SharedSpaceSyncError: Error, Equatable, Sendable {
    case itemLimitExceeded
    case invalidOperationPayload(String)
    case itemNotFound(String)
    case pageOutOfRange
    case pageTooLarge
    case organizerRequired
    case unreadableSource(String)
}

enum SharedSpaceReplicaError: Error, Equatable, Sendable {
    case emptySnapshot
    case unsupportedProtocolVersion(Int)
    case incompletePages
    case duplicatePageIndex(Int)
    case pageOutOfRange(Int)
    case inconsistentMetadata(String)
    case duplicateMemberId(String)
    case duplicateZoneId(String)
    case duplicateItemId(String)
    case crossSpaceItem(String)
    case itemLimitExceeded
    case zoneLimitExceeded
    case pageLimitExceeded
    case rollback(String)
    case sequenceMismatch(expected: UInt64, actual: UInt64)
    case invalidCanvas(String)
}

enum SharedSpaceReplicaDeltaOutcome: Equatable, Sendable {
    case applied
    case duplicate
    case snapshotRequired(String)
}

/// Authoritative catalog publisher, idempotent operation log engine, snapshot pager,
/// and conflict/tombstone resolver.
final class SharedSpaceSyncEngine: @unchecked Sendable {
    private let store: SharedSpaceStore
    private let access: SharedSpaceAccessController
    private let limits: SharedSpaceLimits
    private var lock: NSLock { store.catalogLock }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        store: SharedSpaceStore,
        access: SharedSpaceAccessController,
        limits: SharedSpaceLimits = .current
    ) {
        self.store = store
        self.access = access
        self.limits = limits
    }

    /// Inspects local files/folders and builds metadata-only catalog items + private
    /// `SpaceLocalFileBinding`s without reading original file contents.
    /// When `identity` belongs to the organizer of `spaceId`, applies immediately to the space;
    /// otherwise signs `create_item` operations ready to send to the organizer.
    func prepareLocalPublish(
        spaceId: String,
        identity: SharedSpaceDeviceIdentity,
        urls: [URL],
        parentFolderId: String? = nil,
        canvasPoints: [SpaceCanvasPoint]? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> (report: SharedSpacePublishReport, signedOperations: [SpaceOperation]) {
        var publishedItems: [SpaceItem] = []
        var bindings: [SpaceLocalFileBinding] = []
        var skippedPaths: [String] = []
        var totalSizeBytes: UInt64 = 0
        var signedOps: [SpaceOperation] = []

        let doc = try store.loadSpaceDocument(spaceId: spaceId)
        let accessGen = doc?.space.accessGeneration ?? 1

        func appendItem(_ item: SpaceItem) throws {
            publishedItems.append(item)
            let payloadData = try encoder.encode(SharedSpaceCreateItemPayload(item: item))
            guard let payloadJson = String(data: payloadData, encoding: .utf8) else {
                throw SharedSpaceSyncError.invalidOperationPayload("utf8")
            }
            let op = SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: 0,
                action: .createItem,
                targetItemId: item.itemId,
                accessGeneration: accessGen,
                createdAtMs: nowMs,
                payloadJson: payloadJson,
                signatureB64: ""
            )
            signedOps.append(try identity.signOperation(op))
        }

        let fm = FileManager.default
        for (rootIndex, rootURL) in urls.enumerated() {
            let rootPoint = canvasPoints.flatMap { rootIndex < $0.count ? $0[rootIndex] : nil }
            guard let canonicalRoot = try? SecureFiles.canonicalPath(rootURL.path) else {
                skippedPaths.append(rootURL.path)
                continue
            }
            let rootName = rootURL.lastPathComponent
            let rootValues = try? rootURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isReadableKey])
            if rootValues?.isSymbolicLink == true {
                // Verify root symlink does not fail readability; single symlink roots must stay within their resolved target cleanly.
            }
            if rootValues?.isDirectory == true {
                var folderIdByRelPath: [String: String] = [:]
                let rootItemId = "itm-\(UUID().uuidString.lowercased())"
                let cleanRootTitle = (try? SharedSpaceValidator.validateTitle(rootName, limits: limits)) ?? "Folder"
                let rootFolderItem = SpaceItem(
                    itemId: rootItemId,
                    spaceId: spaceId,
                    kind: .folder,
                    authorDeviceId: identity.deviceId,
                    parentFolderId: parentFolderId,
                    title: cleanRootTitle,
                    noteText: nil,
                    linkURL: nil,
                    file: nil,
                    boardPosition: rootPoint.map { SpaceBoardPosition(x: $0.x, y: $0.y, width: 240, height: 160, zIndex: rootIndex + 1) },
                    revision: 1,
                    createdAtMs: nowMs,
                    updatedAtMs: nowMs,
                    deleted: false
                )
                try appendItem(rootFolderItem)
                folderIdByRelPath[""] = rootItemId

                var visitedDirs: Set<String> = [canonicalRoot]
                func walkDir(_ dirURL: URL, relPrefix: String, parentId: String) throws {
                    guard let children = try? fm.contentsOfDirectory(
                        at: dirURL,
                        includingPropertiesForKeys: [
                            .isDirectoryKey,
                            .isSymbolicLinkKey,
                            .isReadableKey,
                            .fileSizeKey,
                            .contentModificationDateKey,
                            .volumeIdentifierKey,
                            .volumeNameKey,
                        ],
                        options: [.skipsHiddenFiles]
                    ) else {
                        skippedPaths.append(dirURL.path)
                        return
                    }

                    let sorted = children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    for child in sorted {
                        let name = child.lastPathComponent
                        let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                        guard let rv = try? child.resourceValues(forKeys: [
                            .isDirectoryKey,
                            .isSymbolicLinkKey,
                            .isReadableKey,
                            .fileSizeKey,
                            .contentModificationDateKey,
                            .volumeIdentifierKey,
                            .volumeNameKey,
                        ]) else {
                            skippedPaths.append(child.path)
                            continue
                        }

                        if rv.isSymbolicLink == true {
                            skippedPaths.append(child.path)
                            continue
                        }
                        guard let canonicalChild = try? SecureFiles.canonicalPath(child.path),
                              canonicalChild == canonicalRoot || canonicalChild.hasPrefix(canonicalRoot + "/") else {
                            skippedPaths.append(child.path)
                            continue
                        }

                        if rv.isDirectory == true {
                            if visitedDirs.contains(canonicalChild) {
                                skippedPaths.append(child.path)
                                continue
                            }
                            visitedDirs.insert(canonicalChild)
                            let folderId = "itm-\(UUID().uuidString.lowercased())"
                            let cleanFolderTitle = (try? SharedSpaceValidator.validateTitle(name, limits: limits)) ?? name
                            let folderItem = SpaceItem(
                                itemId: folderId,
                                spaceId: spaceId,
                                kind: .folder,
                                authorDeviceId: identity.deviceId,
                                parentFolderId: parentId,
                                title: cleanFolderTitle,
                                noteText: nil,
                                linkURL: nil,
                                file: nil,
                                boardPosition: nil,
                                revision: 1,
                                createdAtMs: nowMs,
                                updatedAtMs: nowMs,
                                deleted: false
                            )
                            try appendItem(folderItem)
                            folderIdByRelPath[relPath] = folderId
                            try walkDir(child, relPrefix: relPath, parentId: folderId)
                        } else {
                            if rv.isReadable == false {
                                skippedPaths.append(child.path)
                                continue
                            }
                            let fullRel = "\(rootName)/\(relPath)"
                            guard (try? SharedSpaceValidator.validateRelativePath(fullRel)) != nil else {
                                skippedPaths.append(child.path)
                                continue
                            }
                            let (item, binding) = try makeFileEntry(
                                fileURL: child,
                                canonicalPath: canonicalChild,
                                relativePath: fullRel,
                                spaceId: spaceId,
                                parentFolderId: parentId,
                                authorDeviceId: identity.deviceId,
                                resourceValues: rv,
                                nowMs: nowMs
                            )
                            totalSizeBytes &+= item.file?.sizeBytes ?? 0
                            bindings.append(binding)
                            try appendItem(item)
                        }
                    }
                }
                try walkDir(rootURL, relPrefix: "", parentId: rootItemId)
            } else {
                guard let rv = try? rootURL.resourceValues(forKeys: [
                    .isReadableKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey,
                    .volumeIdentifierKey,
                    .volumeNameKey,
                ]) else {
                    skippedPaths.append(rootURL.path)
                    continue
                }
                if rv.isSymbolicLink == true || rv.isReadable == false {
                    skippedPaths.append(rootURL.path)
                    continue
                }
                guard (try? SharedSpaceValidator.validateRelativePath(rootName)) != nil else {
                    skippedPaths.append(rootURL.path)
                    continue
                }
                let (item, binding) = try makeFileEntry(
                    fileURL: rootURL,
                    canonicalPath: canonicalRoot,
                    relativePath: rootName,
                    spaceId: spaceId,
                    parentFolderId: parentFolderId,
                    authorDeviceId: identity.deviceId,
                    resourceValues: rv,
                    nowMs: nowMs,
                    boardPosition: rootPoint.map { SpaceBoardPosition(x: $0.x, y: $0.y, width: 240, height: 160, zIndex: rootIndex + 1) }
                )
                totalSizeBytes &+= item.file?.sizeBytes ?? 0
                bindings.append(binding)
                try appendItem(item)
            }
        }

        // Persist owner's private local bindings strictly outside catalog
        if !bindings.isEmpty {
            var existingBindings = try store.loadLocalBindings(spaceId: spaceId)
            existingBindings.append(contentsOf: bindings)
            try store.saveLocalBindings(existingBindings, spaceId: spaceId)
        }

        let report = SharedSpacePublishReport(
            publishedItems: publishedItems,
            createdBindings: bindings,
            skippedPaths: skippedPaths,
            totalSizeBytes: totalSizeBytes
        )
        return (report, signedOps)
    }

    static func signZoneCommand(
        identity: SharedSpaceDeviceIdentity,
        command: SpaceZoneCommand
    ) throws -> SpaceOperation {
        try SharedSpaceValidator.validateIdentifier(command.opId, field: "op_id")
        let encoder = JSONEncoder()
        // Retrying a local command must reproduce the original payload bytes.
        encoder.outputFormatting = [.sortedKeys]
        let action: SpaceOperationAction
        let targetItemId: String?
        let baseItemRevision: UInt64
        let payloadData: Data

        switch command.kind {
        case .createZone(let zoneId, let title, let boardPosition):
            action = .createZone
            targetItemId = nil
            baseItemRevision = 0
            payloadData = try encoder.encode(
                SharedSpaceCreateZonePayload(zoneId: zoneId, title: title, boardPosition: boardPosition)
            )
        case .renameZone(let zoneId, let baseZoneRevision, let title):
            action = .renameZone
            targetItemId = nil
            baseItemRevision = baseZoneRevision
            payloadData = try encoder.encode(
                SharedSpaceRenameZonePayload(zoneId: zoneId, baseZoneRevision: baseZoneRevision, title: title)
            )
        case .moveZone(let zoneId, let baseZoneRevision, let worldOrigin):
            action = .moveZone
            targetItemId = nil
            baseItemRevision = baseZoneRevision
            payloadData = try encoder.encode(
                SharedSpaceMoveZonePayload(zoneId: zoneId, baseZoneRevision: baseZoneRevision, worldOrigin: worldOrigin)
            )
        case .dissolveZone(let zoneId, let baseZoneRevision):
            action = .dissolveZone
            targetItemId = nil
            baseItemRevision = baseZoneRevision
            payloadData = try encoder.encode(
                SharedSpaceDissolveZonePayload(zoneId: zoneId, baseZoneRevision: baseZoneRevision)
            )
        case .putItemInZone(let itemId, let baseRev, let targetZoneId, let baseTargetZoneRevision, let targetWorldOrigin):
            action = .putItemInZone
            targetItemId = itemId
            baseItemRevision = baseRev
            payloadData = try encoder.encode(
                SharedSpacePutItemInZonePayload(
                    targetZoneId: targetZoneId,
                    baseTargetZoneRevision: baseTargetZoneRevision,
                    targetWorldOrigin: targetWorldOrigin
                )
            )
        case .transferItemZone(let itemId, let baseRev, let sourceZoneId, let baseSourceZoneRevision, let targetZoneId, let baseTargetZoneRevision, let targetWorldOrigin):
            action = .transferItemZone
            targetItemId = itemId
            baseItemRevision = baseRev
            payloadData = try encoder.encode(
                SharedSpaceTransferItemZonePayload(
                    sourceZoneId: sourceZoneId,
                    baseSourceZoneRevision: baseSourceZoneRevision,
                    targetZoneId: targetZoneId,
                    baseTargetZoneRevision: baseTargetZoneRevision,
                    targetWorldOrigin: targetWorldOrigin
                )
            )
        case .extractItemFromZone(let itemId, let baseRev, let sourceZoneId, let baseSourceZoneRevision, let targetWorldOrigin):
            action = .extractItemFromZone
            targetItemId = itemId
            baseItemRevision = baseRev
            payloadData = try encoder.encode(
                SharedSpaceExtractItemFromZonePayload(
                    sourceZoneId: sourceZoneId,
                    baseSourceZoneRevision: baseSourceZoneRevision,
                    targetWorldOrigin: targetWorldOrigin
                )
            )
        case .moveCanvasItem(let itemId, let baseRev, let expectedZoneId, let baseZoneRevision, let targetWorldOrigin):
            action = .moveCanvasItem
            targetItemId = itemId
            baseItemRevision = baseRev
            payloadData = try encoder.encode(
                SharedSpaceMoveCanvasItemPayload(
                    expectedZoneId: expectedZoneId,
                    baseZoneRevision: baseZoneRevision,
                    targetWorldOrigin: targetWorldOrigin
                )
            )
        }

        guard let payloadJson = String(data: payloadData, encoding: .utf8) else {
            throw SharedSpaceSyncError.invalidOperationPayload("utf8")
        }
        let op = SpaceOperation(
            opId: command.opId,
            spaceId: command.spaceId,
            sequence: nil,
            authorDeviceId: identity.deviceId,
            baseItemRevision: baseItemRevision,
            action: action,
            targetItemId: targetItemId,
            accessGeneration: command.accessGeneration,
            createdAtMs: command.createdAtMs,
            payloadJson: payloadJson,
            signatureB64: ""
        )
        return try identity.signOperation(op)
    }

    @discardableResult
    func applyZoneCommand(
        spaceId: String,
        actor: SharedSpaceDeviceIdentity,
        command: SpaceZoneCommand,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceOpOutcome {
        guard command.spaceId == spaceId else {
            throw SharedSpaceCryptoError.wrongSpace
        }
        let op = try Self.signZoneCommand(identity: actor, command: command)
        return try applyOperation(
            spaceId: spaceId,
            operation: op,
            guestDeviceId: nil,
            authenticatedActor: (actor.deviceId, actor.publicKeyB64),
            nowMs: nowMs
        )
    }

    @discardableResult
    func applyAuthenticatedZoneOperation(
        spaceId: String,
        actorDeviceId: String,
        actorPublicKeyB64: String,
        operation op: SpaceOperation,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceOpOutcome {
        guard Self.isZoneAction(op.action),
              op.authorDeviceId == actorDeviceId,
              op.sequence == nil,
              op.payloadJson.utf8.count <= limits.maxMessageBytes else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        return try applyOperation(
            spaceId: spaceId,
            operation: op,
            guestDeviceId: nil,
            authenticatedActor: (actorDeviceId, actorPublicKeyB64),
            nowMs: nowMs
        )
    }

    @discardableResult
    func applySignedOperation(
        spaceId: String,
        operation op: SpaceOperation,
        guestDeviceId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceOpOutcome {
        try applyOperation(
            spaceId: spaceId,
            operation: op,
            guestDeviceId: guestDeviceId,
            authenticatedActor: nil,
            nowMs: nowMs
        )
    }

    private func applyOperation(
        spaceId: String,
        operation op: SpaceOperation,
        guestDeviceId: String?,
        authenticatedActor: (deviceId: String, publicKeyB64: String)?,
        nowMs: Int64
    ) throws -> SharedSpaceOpOutcome {
        // A guest channel may submit only its own signed, position-only move.
        if let guestDeviceId {
            guard guestDeviceId == op.authorDeviceId, op.action == .moveItem, op.sequence == nil,
                  op.payloadJson.utf8.count <= 4096 else { throw SharedSpaceAccessError.unauthorizedRole }
        }
        if let authenticatedActor, op.authorDeviceId != authenticatedActor.deviceId {
            throw SharedSpaceAccessError.unauthorizedRole
        }

        lock.lock()
        defer { lock.unlock() }

        guard op.spaceId == spaceId else {
            throw SharedSpaceCryptoError.wrongSpace
        }
        var doc = try access.loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        guard doc.space.spaceId == spaceId else {
            throw SharedSpaceCryptoError.wrongSpace
        }

        let author = try SharedSpaceAccessController.verifyMemberForWrite(
            doc: doc,
            spaceId: spaceId,
            deviceId: op.authorDeviceId,
            expectedPublicKeyB64: authenticatedActor?.publicKeyB64,
            opAccessGeneration: op.accessGeneration
        )
        guard guestDeviceId == nil || author.role == .member else { throw SharedSpaceAccessError.unauthorizedRole }
        try SharedSpaceCrypto.verifyOperation(op, authorPublicKeyB64: author.publicKeyB64)
        if let existing = doc.opLog.first(where: { $0.opId == op.opId }) {
            guard try SharedSpaceCrypto.canonicalOperationBytes(existing) == SharedSpaceCrypto.canonicalOperationBytes(op)
            else { throw SharedSpaceSyncError.invalidOperationPayload("operation ID reused for a different operation") }
            return .duplicate(existingSequence: existing.sequence ?? 0)
        }

        let previousSequence = doc.opLog.last?.sequence ?? doc.compactedThroughSequence ?? 0
        let (nextSequence, seqOverflow) = previousSequence.addingReportingOverflow(1)
        guard !seqOverflow else {
            throw SharedSpaceSyncError.invalidOperationPayload("sequence exhausted")
        }
        let (nextCatalogRevision, catOverflow) = doc.space.catalogRevision.addingReportingOverflow(1)
        guard !catOverflow else {
            throw SharedSpaceSyncError.invalidOperationPayload("revision exhausted")
        }
        var committedOp = op
        committedOp.sequence = nextSequence

        switch op.action {
        case .createItem:
            guard author.role == .organizer || author.role == .member else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard doc.items.count < limits.maxItemsPerSpace else {
                throw SharedSpaceSyncError.itemLimitExceeded
            }
            let payload = try decodePayload(SharedSpaceCreateItemPayload.self, from: op.payloadJson)
            var item = payload.item
            guard item.spaceId == spaceId, item.authorDeviceId == op.authorDeviceId, item.file.map({ $0.sourceDeviceId == op.authorDeviceId }) ?? true else {
                throw SharedSpaceSyncError.invalidOperationPayload("author or space mismatch")
            }
            _ = try SharedSpaceValidator.validateTitle(item.title, limits: limits)
            if let note = item.noteText {
                try SharedSpaceValidator.validateNoteText(note, limits: limits)
            }
            if let link = item.linkURL {
                _ = try SharedSpaceValidator.validateLinkURL(link, limits: limits)
            }
            if let file = item.file {
                try SharedSpaceValidator.validateRelativePath(file.relativePath)
                if let thumbBytes = file.thumbnailBytes, thumbBytes > limits.maxThumbnailBytes {
                    throw SharedSpaceSyncError.invalidOperationPayload("thumbnail exceeds max_thumbnail_bytes")
                }
            }
            if let existing = doc.items.first(where: { $0.itemId == item.itemId }) {
                if existing.deleted {
                    return .rejectedDeleted(itemId: item.itemId)
                }
                return .duplicate(existingSequence: nextSequence)
            }
            item.revision = max(1, item.revision)
            item.deleted = false
            doc.items.append(item)

        case .updateNote:
            guard author.role == .organizer || author.role == .member else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            guard doc.items[idx].authorDeviceId == op.authorDeviceId else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            let payload = try decodePayload(SharedSpaceUpdateNotePayload.self, from: op.payloadJson)
            try SharedSpaceValidator.validateNoteText(payload.noteText, limits: limits)

            if op.baseItemRevision != doc.items[idx].revision {
                return .noteConflict(
                    itemId: targetId,
                    serverRevision: doc.items[idx].revision,
                    serverText: doc.items[idx].noteText ?? "",
                    rejectedDraftText: payload.noteText
                )
            }
            doc.items[idx].noteText = payload.noteText
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .updateLink:
            guard author.role == .organizer || author.role == .member else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            guard doc.items[idx].authorDeviceId == op.authorDeviceId else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            let payload = try decodePayload(SharedSpaceUpdateLinkPayload.self, from: op.payloadJson)
            let validURL = try SharedSpaceValidator.validateLinkURL(payload.linkURL, limits: limits)
            if op.baseItemRevision != doc.items[idx].revision {
                return .versionConflict(itemId: targetId, serverRevision: doc.items[idx].revision)
            }
            doc.items[idx].linkURL = validURL.absoluteString
            if let title = payload.title {
                doc.items[idx].title = try SharedSpaceValidator.validateTitle(title, limits: limits)
            }
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .moveItem:
            guard author.role == .organizer || author.role == .member else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            guard guestDeviceId != nil || doc.items[idx].authorDeviceId == op.authorDeviceId else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            let payload = try decodePayload(SharedSpaceMoveItemPayload.self, from: op.payloadJson)
            if guestDeviceId != nil {
                let item = doc.items[idx]
                guard item.spaceId == spaceId, item.zoneId == nil, payload.parentFolderId == nil,
                      let old = item.boardPosition, let next = payload.boardPosition,
                      old.width == next.width, old.height == next.height, old.zIndex == next.zIndex,
                      let fields = try? JSONSerialization.jsonObject(with: Data(op.payloadJson.utf8)) as? [String: Any],
                      fields.keys.allSatisfy({ $0 == "board_position" || $0 == "parent_folder_id" }),
                      let frame = fields["board_position"] as? [String: Any],
                      Set(frame.keys) == ["x", "y", "width", "height", "z_index"] else {
                    throw SharedSpaceAccessError.unauthorizedRole
                }
            }
            guard doc.items[idx].revision < UInt64.max, payload.boardPosition?.isValidCanvasFrame != false
            else { throw SharedSpaceSyncError.invalidOperationPayload("invalid card move") }
            if op.baseItemRevision != doc.items[idx].revision {
                return .positionConflict(
                    itemId: targetId,
                    serverRevision: doc.items[idx].revision,
                    acceptedPosition: doc.items[idx].boardPosition
                )
            }
            if guestDeviceId == nil && doc.items[idx].zoneId != nil && payload.boardPosition != nil {
                throw SharedSpaceSyncError.invalidOperationPayload("cannot move zoned item without zone revision")
            }
            if let parentFolderId = payload.parentFolderId {
                doc.items[idx].parentFolderId = parentFolderId
            }
            if let boardPos = payload.boardPosition {
                doc.items[idx].boardPosition = boardPos
            }
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .renameItem:
            guard author.role == .organizer || author.role == .member else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            guard doc.items[idx].authorDeviceId == op.authorDeviceId || author.role == .organizer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            let payload = try decodePayload(SharedSpaceRenameItemPayload.self, from: op.payloadJson)
            doc.items[idx].title = try SharedSpaceValidator.validateTitle(payload.title, limits: limits)
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .unpublishItem, .deleteItem:
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            if doc.items[idx].deleted {
                return .duplicate(existingSequence: nextSequence)
            }
            if author.role == .viewer {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            if author.role == .member && doc.items[idx].authorDeviceId != op.authorDeviceId {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            doc.items[idx].deleted = true
            doc.items[idx].file?.availability = .unpublished
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .updateFileState:
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            guard doc.items[idx].file?.sourceDeviceId == op.authorDeviceId || author.role == .organizer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            let payload = try decodePayload(SharedSpaceUpdateFileStatePayload.self, from: op.payloadJson)
            doc.items[idx].file?.availability = payload.availability
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .updateFileVersion:
            guard let targetId = op.targetItemId,
                  let idx = doc.items.firstIndex(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            if doc.items[idx].deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            // Only the file's owner can update its content version (never replace another user's file).
            guard doc.items[idx].file?.sourceDeviceId == op.authorDeviceId else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            if op.baseItemRevision != doc.items[idx].revision {
                return .versionConflict(itemId: targetId, serverRevision: doc.items[idx].revision)
            }
            let payload = try decodePayload(SharedSpaceUpdateFileVersionPayload.self, from: op.payloadJson)
            doc.items[idx].file?.sizeBytes = payload.sizeBytes
            doc.items[idx].file?.contentVersion = payload.contentVersion
            doc.items[idx].file?.sha256Hex = payload.sha256Hex
            doc.items[idx].file?.availability = .available
            doc.items[idx].revision += 1
            doc.items[idx].updatedAtMs = op.createdAtMs

        case .createZone:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .createZone)
            guard op.targetItemId == nil else {
                throw SharedSpaceSyncError.invalidOperationPayload("create_zone must not set target_item_id")
            }
            let payload = try decodePayload(SharedSpaceCreateZonePayload.self, from: op.payloadJson)
            try doc.createZone(
                zoneId: payload.zoneId,
                title: payload.title,
                authorDeviceId: author.deviceId,
                boardPosition: payload.boardPosition
            )

        case .renameZone:
            guard author.role != .viewer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard op.targetItemId == nil else {
                throw SharedSpaceSyncError.invalidOperationPayload("rename_zone must not set target_item_id")
            }
            let payload = try decodePayload(SharedSpaceRenameZonePayload.self, from: op.payloadJson)
            guard let zone = doc.canvasZone(payload.zoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.zoneId)
            }
            try SharedSpaceAccessController.checkZonePermission(
                actor: author,
                permission: .manageZone,
                targetZoneAuthorId: zone.authorDeviceId
            )
            if payload.baseZoneRevision != zone.revision {
                return .zoneConflict(
                    zoneId: payload.zoneId,
                    serverZoneRevision: zone.revision,
                    itemId: nil,
                    serverItemRevision: nil,
                    serverItemZoneId: nil
                )
            }
            try doc.renameZone(zoneId: payload.zoneId, newTitle: payload.title)

        case .moveZone:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .moveSharedObject)
            guard op.targetItemId == nil else {
                throw SharedSpaceSyncError.invalidOperationPayload("move_zone must not set target_item_id")
            }
            let payload = try decodePayload(SharedSpaceMoveZonePayload.self, from: op.payloadJson)
            guard let zone = doc.canvasZone(payload.zoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.zoneId)
            }
            if payload.baseZoneRevision != zone.revision {
                return .zoneConflict(
                    zoneId: payload.zoneId,
                    serverZoneRevision: zone.revision,
                    itemId: nil,
                    serverItemRevision: nil,
                    serverItemZoneId: nil
                )
            }
            try doc.moveZone(zoneId: payload.zoneId, worldOrigin: payload.worldOrigin)

        case .dissolveZone:
            guard author.role != .viewer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            guard op.targetItemId == nil else {
                throw SharedSpaceSyncError.invalidOperationPayload("dissolve_zone must not set target_item_id")
            }
            let payload = try decodePayload(SharedSpaceDissolveZonePayload.self, from: op.payloadJson)
            guard let zone = doc.canvasZone(payload.zoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.zoneId)
            }
            try SharedSpaceAccessController.checkZonePermission(
                actor: author,
                permission: .manageZone,
                targetZoneAuthorId: zone.authorDeviceId
            )
            if payload.baseZoneRevision != zone.revision {
                return .zoneConflict(
                    zoneId: payload.zoneId,
                    serverZoneRevision: zone.revision,
                    itemId: nil,
                    serverItemRevision: nil,
                    serverItemZoneId: nil
                )
            }
            try doc.dissolveZone(zoneId: payload.zoneId, updatedAtMs: op.createdAtMs)

        case .putItemInZone:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .moveSharedObject)
            guard let targetId = op.targetItemId,
                  let item = doc.items.first(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(op.targetItemId ?? "")
            }
            let payload = try decodePayload(SharedSpacePutItemInZonePayload.self, from: op.payloadJson)
            guard item.spaceId == spaceId else {
                throw SharedSpaceCryptoError.wrongSpace
            }
            if item.deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            guard let zone = doc.canvasZone(payload.targetZoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.targetZoneId)
            }
            if op.baseItemRevision != item.revision || payload.baseTargetZoneRevision != zone.revision {
                return .zoneConflict(
                    zoneId: payload.targetZoneId,
                    serverZoneRevision: zone.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            try doc.putItemInZone(
                itemId: targetId,
                targetZoneId: payload.targetZoneId,
                targetWorldOrigin: payload.targetWorldOrigin,
                updatedAtMs: op.createdAtMs
            )

        case .transferItemZone:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .moveSharedObject)
            guard let targetId = op.targetItemId else {
                throw SharedSpaceSyncError.itemNotFound("")
            }
            let payload = try decodePayload(SharedSpaceTransferItemZonePayload.self, from: op.payloadJson)
            guard payload.sourceZoneId != payload.targetZoneId else {
                throw SpaceCanvasError.sameZoneTransfer(payload.sourceZoneId)
            }
            guard let item = doc.items.first(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(targetId)
            }
            guard item.spaceId == spaceId else {
                throw SharedSpaceCryptoError.wrongSpace
            }
            if item.deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            if op.baseItemRevision != item.revision || item.zoneId != payload.sourceZoneId {
                return .zoneConflict(
                    zoneId: payload.sourceZoneId,
                    serverZoneRevision: doc.canvasZone(payload.sourceZoneId)?.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            guard let srcZone = doc.canvasZone(payload.sourceZoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.sourceZoneId)
            }
            guard let dstZone = doc.canvasZone(payload.targetZoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.targetZoneId)
            }
            if payload.baseSourceZoneRevision != srcZone.revision {
                return .zoneConflict(
                    zoneId: payload.sourceZoneId,
                    serverZoneRevision: srcZone.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            if payload.baseTargetZoneRevision != dstZone.revision {
                return .zoneConflict(
                    zoneId: payload.targetZoneId,
                    serverZoneRevision: dstZone.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            try doc.transferItemZone(
                itemId: targetId,
                sourceZoneId: payload.sourceZoneId,
                targetZoneId: payload.targetZoneId,
                targetWorldOrigin: payload.targetWorldOrigin,
                updatedAtMs: op.createdAtMs
            )

        case .extractItemFromZone:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .moveSharedObject)
            guard let targetId = op.targetItemId else {
                throw SharedSpaceSyncError.itemNotFound("")
            }
            let payload = try decodePayload(SharedSpaceExtractItemFromZonePayload.self, from: op.payloadJson)
            guard let item = doc.items.first(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(targetId)
            }
            guard item.spaceId == spaceId else {
                throw SharedSpaceCryptoError.wrongSpace
            }
            if item.deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            if op.baseItemRevision != item.revision || item.zoneId != payload.sourceZoneId {
                return .zoneConflict(
                    zoneId: payload.sourceZoneId,
                    serverZoneRevision: doc.canvasZone(payload.sourceZoneId)?.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            guard let srcZone = doc.canvasZone(payload.sourceZoneId) else {
                throw SpaceCanvasError.zoneNotFound(payload.sourceZoneId)
            }
            if payload.baseSourceZoneRevision != srcZone.revision {
                return .zoneConflict(
                    zoneId: payload.sourceZoneId,
                    serverZoneRevision: srcZone.revision,
                    itemId: targetId,
                    serverItemRevision: item.revision,
                    serverItemZoneId: item.zoneId
                )
            }
            try doc.extractItemFromZone(
                itemId: targetId,
                sourceZoneId: payload.sourceZoneId,
                targetWorldOrigin: payload.targetWorldOrigin,
                updatedAtMs: op.createdAtMs
            )

        case .moveCanvasItem:
            try SharedSpaceAccessController.checkZonePermission(actor: author, permission: .moveSharedObject)
            guard let targetId = op.targetItemId else {
                throw SharedSpaceSyncError.itemNotFound("")
            }
            let payload = try decodePayload(SharedSpaceMoveCanvasItemPayload.self, from: op.payloadJson)
            guard (payload.expectedZoneId != nil) == (payload.baseZoneRevision != nil) else {
                throw SharedSpaceSyncError.invalidOperationPayload(
                    "expected_zone_id and base_zone_revision must both be set or omitted"
                )
            }
            guard let item = doc.items.first(where: { $0.itemId == targetId }) else {
                throw SharedSpaceSyncError.itemNotFound(targetId)
            }
            guard item.spaceId == spaceId else {
                throw SharedSpaceCryptoError.wrongSpace
            }
            if item.deleted {
                return .rejectedDeleted(itemId: targetId)
            }
            if op.baseItemRevision != item.revision || item.zoneId != payload.expectedZoneId {
                if let zid = item.zoneId ?? payload.expectedZoneId {
                    return .zoneConflict(
                        zoneId: zid,
                        serverZoneRevision: doc.canvasZone(zid)?.revision,
                        itemId: targetId,
                        serverItemRevision: item.revision,
                        serverItemZoneId: item.zoneId
                    )
                }
                return .positionConflict(
                    itemId: targetId,
                    serverRevision: item.revision,
                    acceptedPosition: item.boardPosition
                )
            }
            if let zid = payload.expectedZoneId {
                guard let zone = doc.canvasZone(zid) else {
                    throw SpaceCanvasError.zoneNotFound(zid)
                }
                if payload.baseZoneRevision != zone.revision {
                    return .zoneConflict(
                        zoneId: zid,
                        serverZoneRevision: zone.revision,
                        itemId: targetId,
                        serverItemRevision: item.revision,
                        serverItemZoneId: item.zoneId
                    )
                }
            }
            try doc.moveCanvasItem(
                itemId: targetId,
                targetWorldOrigin: payload.targetWorldOrigin,
                updatedAtMs: op.createdAtMs
            )

        case .setMemberRole, .revokeMember, .saveSpace, .extendExpiry, .closeSpace:
            guard author.role == .organizer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
        }

        doc.space.catalogRevision = nextCatalogRevision
        doc.space.lastSyncedAtMs = nowMs
        doc.opLog.append(committedOp)
        if doc.opLog.count > limits.maxOpLogEntries {
            let overflow = doc.opLog.count - limits.maxOpLogEntries
            let lastDropped = doc.opLog[overflow - 1].sequence ?? doc.compactedThroughSequence ?? 0
            doc.compactedThroughSequence = lastDropped
            doc.opLog.removeFirst(overflow)
        }

        try store.saveSpaceDocument(doc)
        if (op.action == .deleteItem || op.action == .unpublishItem), let itemId = op.targetItemId {
            // Cleanup failure must not turn a committed operation into a failed one.
            try? store.releaseDeletedSnapshot(spaceId: doc.space.spaceId, itemId: itemId)
        }
        return .applied(sequence: nextSequence, catalogRevision: doc.space.catalogRevision)
    }

    /// Computes paginated snapshots from a single locked document state, bounded by both
    /// `snapshotPageSize` (zones + items) AND final encoded `maxSnapshotPageBytes`.
    func buildAllSnapshotPages(
        spaceId: String,
        requesterDeviceId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> [SpaceSnapshotPage] {
        // Gate authorization through accessController first.
        let doc = try access.authorizedDocument(spaceId: spaceId, requesterDeviceId: requesterDeviceId, nowMs: nowMs)
        try doc.validateCanvas()

        let snapshotSequence = doc.opLog.last?.sequence ?? doc.compactedThroughSequence ?? 0
        let pageSize = max(1, limits.snapshotPageSize)
        let canvasSchemaVersion = doc.canvas?.schemaVersion
        let allZones = doc.canvas?.zones ?? []
        let allItems = doc.items

        enum SnapshotEntry {
            case zone(SpaceCanvasZone)
            case item(SpaceItem)
        }

        if allZones.isEmpty && allItems.isEmpty {
            let page = SpaceSnapshotPage(
                protocolVersion: limits.protocolVersion,
                space: doc.space,
                members: doc.members,
                pageIndex: 0,
                totalPages: 1,
                snapshotSequence: snapshotSequence,
                canvas: doc.canvas.map { SpaceCanvasLayout(schemaVersion: $0.schemaVersion, zones: []) },
                items: []
            )
            let bytes = try encoder.encode(page).count
            guard bytes <= limits.maxSnapshotPageBytes else {
                throw SharedSpaceSyncError.pageTooLarge
            }
            return [page]
        }

        func buildPage(entries: [SnapshotEntry], pageIndex: Int, totalPages: Int) -> SpaceSnapshotPage {
            var zones: [SpaceCanvasZone] = []
            var items: [SpaceItem] = []
            for entry in entries {
                switch entry {
                case .zone(let z): zones.append(z)
                case .item(let i): items.append(i)
                }
            }
            let pageCanvas: SpaceCanvasLayout?
            if let version = canvasSchemaVersion {
                if !zones.isEmpty || (pageIndex == 0 && allZones.isEmpty) {
                    pageCanvas = SpaceCanvasLayout(schemaVersion: version, zones: zones)
                } else {
                    pageCanvas = nil
                }
            } else {
                pageCanvas = nil
            }
            return SpaceSnapshotPage(
                protocolVersion: limits.protocolVersion,
                space: doc.space,
                members: doc.members,
                pageIndex: pageIndex,
                totalPages: totalPages,
                snapshotSequence: snapshotSequence,
                canvas: pageCanvas,
                items: items
            )
        }

        let envelopeSample = SpaceSnapshotPage(
            protocolVersion: limits.protocolVersion,
            space: doc.space,
            members: doc.members,
            pageIndex: 0,
            totalPages: 1,
            snapshotSequence: snapshotSequence,
            canvas: doc.canvas.map { SpaceCanvasLayout(schemaVersion: $0.schemaVersion, zones: []) },
            items: []
        )
        let baseOverhead = try encoder.encode(envelopeSample).count

        var entries: [SnapshotEntry] = []
        entries.reserveCapacity(allZones.count + allItems.count)
        for z in allZones { entries.append(.zone(z)) }
        for i in allItems { entries.append(.item(i)) }

        var buckets: [[SnapshotEntry]] = []
        var current: [SnapshotEntry] = []
        var currentBytes = baseOverhead

        for entry in entries {
            let entryBytes: Int
            switch entry {
            case .zone(let z): entryBytes = try encoder.encode(z).count
            case .item(let i): entryBytes = try encoder.encode(i).count
            }
            let wouldExceedCount = current.count >= pageSize
            let wouldExceedBytes = !current.isEmpty && (currentBytes + entryBytes + 4 > limits.maxSnapshotPageBytes)
            if wouldExceedCount || wouldExceedBytes {
                buckets.append(current)
                current = []
                currentBytes = baseOverhead
            }
            current.append(entry)
            currentBytes += entryBytes + 2
        }
        if !current.isEmpty {
            buckets.append(current)
        }

        // Verify actual final encoded JSON byte length of every page; split if metadata/digits pushed it over.
        while true {
            let total = buckets.count
            var pages: [SpaceSnapshotPage] = []
            pages.reserveCapacity(total)
            var splitIndex: Int?
            for idx in 0..<total {
                let page = buildPage(entries: buckets[idx], pageIndex: idx, totalPages: total)
                let encodedLen = try encoder.encode(page).count
                if encodedLen > limits.maxSnapshotPageBytes {
                    if buckets[idx].count <= 1 {
                        throw SharedSpaceSyncError.pageTooLarge
                    }
                    splitIndex = idx
                    break
                }
                pages.append(page)
            }
            if let splitIdx = splitIndex {
                let overflow = buckets[splitIdx].removeLast()
                buckets.insert([overflow], at: splitIdx + 1)
                continue
            }
            return pages
        }
    }

    func fetchDelta(
        spaceId: String,
        requesterDeviceId: String,
        sinceSequence: UInt64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceDeltaResponse {
        let doc = try access.authorizedDocument(spaceId: spaceId, requesterDeviceId: requesterDeviceId, nowMs: nowMs)

        let gapFloor = doc.compactedThroughSequence ?? 0
        if sinceSequence < gapFloor {
            return .snapshotRequired(catalogRevision: doc.space.catalogRevision)
        }
        let latestSequence = doc.opLog.last?.sequence ?? gapFloor
        if sinceSequence >= latestSequence {
            return .upToDate(catalogRevision: doc.space.catalogRevision)
        }
        let missing = doc.opLog.filter { ($0.sequence ?? 0) > sinceSequence }
        return .delta(ops: missing, catalogRevision: doc.space.catalogRevision)
    }

    private func makeFileEntry(
        fileURL: URL,
        canonicalPath: String,
        relativePath: String,
        spaceId: String,
        parentFolderId: String?,
        authorDeviceId: String,
        resourceValues rv: URLResourceValues,
        nowMs: Int64,
        boardPosition: SpaceBoardPosition? = nil
    ) throws -> (SpaceItem, SpaceLocalFileBinding) {
        let size = UInt64(max(0, rv.fileSize ?? 0))
        let modMs = Int64((rv.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let contentVersion = "v1-\(size)-\(modMs)"
        let itemId = "itm-\(UUID().uuidString.lowercased())"
        let displayName = fileURL.lastPathComponent
        let cleanTitle = (try? SharedSpaceValidator.validateTitle(displayName, limits: limits)) ?? "File"

        let volId: String
        if let rawId = rv.volumeIdentifier {
            volId = String(describing: rawId)
        } else {
            volId = "local-volume"
        }
        let volName = rv.volumeName ?? "Local"

        let meta = SpaceFileMetadata(
            sourceDeviceId: authorDeviceId,
            displayName: displayName,
            relativePath: relativePath,
            sizeBytes: size,
            mimeType: Self.mimeTypeForExtension(fileURL.pathExtension),
            contentVersion: contentVersion,
            sha256Hex: nil,
            availability: .available,
            thumbnailRef: nil,
            thumbnailWidth: nil,
            thumbnailHeight: nil,
            thumbnailBytes: nil
        )
        let item = SpaceItem(
            itemId: itemId,
            spaceId: spaceId,
            kind: .file,
            authorDeviceId: authorDeviceId,
            parentFolderId: parentFolderId,
            title: cleanTitle,
            noteText: nil,
            linkURL: nil,
            file: meta,
            boardPosition: boardPosition,
            revision: 1,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            deleted: false
        )
        let binding = SpaceLocalFileBinding(
            itemId: itemId,
            spaceId: spaceId,
            localPath: canonicalPath,
            volumeIdentifier: volId,
            volumeName: volName,
            expectedSizeBytes: size,
            expectedModifiedAtMs: modMs,
            verifiedContentVersion: contentVersion,
            bookmarkB64: nil,
            readable: true,
            lastCheckedAtMs: nowMs
        )
        return (item, binding)
    }

    private func decodePayload<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        guard let data = json.data(using: .utf8) else {
            throw SharedSpaceSyncError.invalidOperationPayload("utf8")
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw SharedSpaceSyncError.invalidOperationPayload(error.localizedDescription)
        }
    }

    private static func isZoneAction(_ action: SpaceOperationAction) -> Bool {
        switch action {
        case .createZone, .renameZone, .moveZone, .dissolveZone,
             .putItemInZone, .transferItemZone, .extractItemFromZone, .moveCanvasItem:
            return true
        case .createItem, .updateNote, .updateLink, .moveItem, .renameItem,
             .unpublishItem, .deleteItem, .updateFileState, .updateFileVersion,
             .setMemberRole, .revokeMember, .saveSpace, .extendExpiry, .closeSpace:
            return false
        }
    }

    private static func mimeTypeForExtension(_ ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "heic", "heif": "image/heic"
        case "pdf": "application/pdf"
        case "mov": "video/quicktime"
        case "mp4": "video/mp4"
        default: "application/octet-stream"
        }
    }
}

/// Client-side read/replica cache applying snapshots atomically and merging idempotent deltas
/// while respecting deleted tombstones and organizer-offline timestamps.
final class SharedSpaceClientReplica: @unchecked Sendable {
    private let limits: SharedSpaceLimits
    private let encoder = JSONEncoder()
    private(set) var space: SharedSpace?
    private(set) var members: [SpaceDeviceMember] = []
    private(set) var canvas: SpaceCanvasLayout?
    private(set) var itemsById: [String: SpaceItem] = [:]
    private(set) var deletedItemIds: Set<String> = []
    private(set) var appliedOpIds: Set<String> = []
    private var appliedOpDigests: [String: Data] = [:]
    private(set) var lastSequence: UInt64 = 0
    private(set) var requiresSnapshot: Bool = false
    private var hasAuthoritativeSequence: Bool = false

    init(limits: SharedSpaceLimits = .current) {
        self.limits = limits
    }

    var isSynchronized: Bool {
        space != nil && !requiresSnapshot
    }

    func canvasZone(_ zoneId: String) -> SpaceCanvasZone? {
        canvas?.zones.first { $0.zoneId == zoneId }
    }

    func worldPosition(for item: SpaceItem) -> SpaceBoardPosition? {
        guard let space else { return nil }
        let doc = SharedSpaceDocument(
            space: space,
            members: members,
            items: Array(itemsById.values),
            opLog: [],
            invites: [],
            canvas: canvas
        )
        return doc.worldPosition(for: item)
    }

    func applySnapshotPages(_ pages: [SpaceSnapshotPage]) throws {
        guard let first = pages.first else {
            throw SharedSpaceReplicaError.emptySnapshot
        }
        let expectedTotal = first.totalPages
        guard expectedTotal >= 1 else {
            throw SharedSpaceReplicaError.incompletePages
        }
        guard pages.count == expectedTotal else {
            throw SharedSpaceReplicaError.incompletePages
        }

        let maxCount = max(1, limits.snapshotPageSize)
        var byIndex: [Int: SpaceSnapshotPage] = [:]
        for page in pages {
            guard page.protocolVersion == limits.protocolVersion else {
                throw SharedSpaceReplicaError.unsupportedProtocolVersion(page.protocolVersion)
            }
            guard page.totalPages == expectedTotal else {
                throw SharedSpaceReplicaError.inconsistentMetadata("total_pages mismatch")
            }
            guard page.pageIndex >= 0 && page.pageIndex < expectedTotal else {
                throw SharedSpaceReplicaError.pageOutOfRange(page.pageIndex)
            }
            guard byIndex[page.pageIndex] == nil else {
                throw SharedSpaceReplicaError.duplicatePageIndex(page.pageIndex)
            }
            guard page.space == first.space else {
                throw SharedSpaceReplicaError.inconsistentMetadata("space mismatch across pages")
            }
            guard page.members == first.members else {
                throw SharedSpaceReplicaError.inconsistentMetadata("members mismatch across pages")
            }
            guard page.snapshotSequence == first.snapshotSequence else {
                throw SharedSpaceReplicaError.inconsistentMetadata("snapshot_sequence mismatch across pages")
            }
            let entryCount = (page.canvas?.zones.count ?? 0) + page.items.count
            guard entryCount <= maxCount else {
                throw SharedSpaceReplicaError.pageLimitExceeded
            }
            let encodedSize = (try? encoder.encode(page).count) ?? (limits.maxSnapshotPageBytes + 1)
            guard encodedSize <= limits.maxSnapshotPageBytes else {
                throw SharedSpaceReplicaError.pageLimitExceeded
            }
            byIndex[page.pageIndex] = page
        }

        var memberIds = Set<String>()
        for member in first.members {
            guard memberIds.insert(member.deviceId).inserted else {
                throw SharedSpaceReplicaError.duplicateMemberId(member.deviceId)
            }
        }

        let candidateSeq = first.snapshotSequence
        if let currentSpace = self.space {
            guard first.space.spaceId == currentSpace.spaceId else {
                throw SharedSpaceReplicaError.rollback("space_id changed")
            }
            guard first.space.accessGeneration >= currentSpace.accessGeneration else {
                throw SharedSpaceReplicaError.rollback("access_generation rollback")
            }
            guard first.space.catalogRevision >= currentSpace.catalogRevision else {
                throw SharedSpaceReplicaError.rollback("catalog_revision rollback")
            }
            if let seq = candidateSeq {
                guard seq >= self.lastSequence else {
                    throw SharedSpaceReplicaError.rollback("snapshot_sequence rollback")
                }
            } else if self.lastSequence > 0 {
                throw SharedSpaceReplicaError.rollback("missing snapshot_sequence would roll back sequence")
            }
        }

        var sawCanvas = false
        var canvasSchemaVersion = 1
        var allZones: [SpaceCanvasZone] = []
        var seenZoneIds = Set<String>()
        var allItems: [SpaceItem] = []
        var newItems: [String: SpaceItem] = [:]
        var newDeleted = Set<String>()

        for idx in 0..<expectedTotal {
            guard let page = byIndex[idx] else {
                throw SharedSpaceReplicaError.incompletePages
            }
            if let pageCanvas = page.canvas {
                if !sawCanvas {
                    sawCanvas = true
                    canvasSchemaVersion = pageCanvas.schemaVersion
                } else if pageCanvas.schemaVersion != canvasSchemaVersion {
                    throw SharedSpaceReplicaError.invalidCanvas("canvas schema_version mismatch across pages")
                }
                guard pageCanvas.schemaVersion == 1 else {
                    throw SharedSpaceReplicaError.invalidCanvas("unsupported canvas schema_version \(pageCanvas.schemaVersion)")
                }
                for zone in pageCanvas.zones {
                    guard seenZoneIds.insert(zone.zoneId).inserted else {
                        throw SharedSpaceReplicaError.duplicateZoneId(zone.zoneId)
                    }
                    allZones.append(zone)
                    guard allZones.count <= limits.maxItemsPerSpace else {
                        throw SharedSpaceReplicaError.zoneLimitExceeded
                    }
                }
            }
            for item in page.items {
                guard item.spaceId == first.space.spaceId else {
                    throw SharedSpaceReplicaError.crossSpaceItem(item.itemId)
                }
                guard newItems[item.itemId] == nil else {
                    throw SharedSpaceReplicaError.duplicateItemId(item.itemId)
                }
                allItems.append(item)
                guard allItems.count <= limits.maxItemsPerSpace else {
                    throw SharedSpaceReplicaError.itemLimitExceeded
                }
                newItems[item.itemId] = item
                if item.deleted {
                    newDeleted.insert(item.itemId)
                }
            }
        }

        let assembledCanvas: SpaceCanvasLayout? = sawCanvas
            ? SpaceCanvasLayout(schemaVersion: canvasSchemaVersion, zones: allZones)
            : nil
        let candidateDoc = SharedSpaceDocument(
            space: first.space,
            members: first.members,
            items: allItems,
            opLog: [],
            invites: [],
            canvas: assembledCanvas
        )
        do {
            try candidateDoc.validateCanvas()
        } catch {
            throw SharedSpaceReplicaError.invalidCanvas("\(error)")
        }

        self.space = first.space
        self.members = first.members
        self.canvas = assembledCanvas
        self.itemsById = newItems
        self.deletedItemIds = newDeleted
        self.appliedOpIds.removeAll()
        self.appliedOpDigests.removeAll()
        self.lastSequence = candidateSeq ?? 0
        self.hasAuthoritativeSequence = candidateSeq != nil
        self.requiresSnapshot = false
    }

    func replaceWithSnapshotPages(_ pages: [SpaceSnapshotPage], atSequence sequence: UInt64) {
        guard let first = pages.first else { return }
        let authoritative = first.snapshotSequence ?? 0
        guard sequence == authoritative else { return }
        try? applySnapshotPages(pages)
    }

    @discardableResult
    func applyDeltaOperation(_ op: SpaceOperation) -> SharedSpaceReplicaDeltaOutcome {
        if requiresSnapshot {
            return .snapshotRequired("replica requires snapshot")
        }
        guard let currentSpace = self.space else {
            requiresSnapshot = true
            return .snapshotRequired("replica has no snapshot")
        }
        let canonicalBytes: Data
        do {
            canonicalBytes = try SharedSpaceCrypto.canonicalOperationBytes(op)
        } catch {
            requiresSnapshot = true
            return .snapshotRequired("invalid operation fields")
        }
        if appliedOpIds.contains(op.opId) {
            if op.spaceId == currentSpace.spaceId && appliedOpDigests[op.opId] == canonicalBytes {
                return .duplicate
            }
            requiresSnapshot = true
            return .snapshotRequired("op_id reused with different content")
        }
        guard op.spaceId == currentSpace.spaceId else {
            requiresSnapshot = true
            return .snapshotRequired("wrong space")
        }
        guard let seq = op.sequence else {
            requiresSnapshot = true
            return .snapshotRequired("missing operation sequence")
        }
        if hasAuthoritativeSequence && seq <= lastSequence && op.accessGeneration <= currentSpace.accessGeneration {
            return .duplicate
        }
        guard hasAuthoritativeSequence else {
            requiresSnapshot = true
            return .snapshotRequired("legacy snapshot lacks authoritative sequence")
        }
        let (expectedSeq, seqOverflow) = lastSequence.addingReportingOverflow(1)
        guard !seqOverflow, seq == expectedSeq else {
            requiresSnapshot = true
            return .snapshotRequired("sequence gap")
        }
        guard op.accessGeneration == currentSpace.accessGeneration else {
            requiresSnapshot = true
            return .snapshotRequired("access_generation mismatch")
        }
        let (nextCatalogRevision, revOverflow) = currentSpace.catalogRevision.addingReportingOverflow(1)
        guard !revOverflow else {
            requiresSnapshot = true
            return .snapshotRequired("catalog revision exhausted")
        }
        guard let data = op.payloadJson.data(using: .utf8) else {
            requiresSnapshot = true
            return .snapshotRequired("invalid utf8 payload")
        }

        let decoder = JSONDecoder()
        let orderedItems = itemsById.values.sorted { $0.itemId < $1.itemId }
        var draft = SharedSpaceDocument(
            space: currentSpace,
            members: members,
            items: orderedItems,
            opLog: [],
            invites: [],
            canvas: canvas
        )

        func fail(_ reason: String) -> SharedSpaceReplicaDeltaOutcome {
            requiresSnapshot = true
            return .snapshotRequired(reason)
        }

        do {
            switch op.action {
            case .createItem:
                let payload = try decoder.decode(SharedSpaceCreateItemPayload.self, from: data)
                var item = payload.item
                if let targetId = op.targetItemId, targetId != item.itemId {
                    return fail("create_item target_item_id mismatch")
                }
                guard item.spaceId == currentSpace.spaceId,
                      item.authorDeviceId == op.authorDeviceId,
                      item.file.map({ $0.sourceDeviceId == op.authorDeviceId }) ?? true else {
                    return fail("create_item author or space mismatch")
                }
                _ = try SharedSpaceValidator.validateTitle(item.title, limits: limits)
                if let note = item.noteText { try SharedSpaceValidator.validateNoteText(note, limits: limits) }
                if let link = item.linkURL { _ = try SharedSpaceValidator.validateLinkURL(link, limits: limits) }
                if let file = item.file {
                    try SharedSpaceValidator.validateRelativePath(file.relativePath)
                    if let tb = file.thumbnailBytes, tb > limits.maxThumbnailBytes {
                        return fail("thumbnail exceeds limit")
                    }
                }
                if deletedItemIds.contains(item.itemId) || itemsById[item.itemId] != nil {
                    return fail("create_item conflicts with existing or deleted item")
                }
                guard draft.items.count < limits.maxItemsPerSpace else {
                    return fail("item limit exceeded")
                }
                item.revision = max(1, item.revision)
                item.deleted = false
                draft.items.append(item)

            case .updateNote:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("update_note target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceUpdateNotePayload.self, from: data)
                try SharedSpaceValidator.validateNoteText(payload.noteText, limits: limits)
                guard op.baseItemRevision == draft.items[idx].revision else {
                    return fail("update_note revision mismatch")
                }
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].noteText = payload.noteText
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .updateLink:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("update_link target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceUpdateLinkPayload.self, from: data)
                let validURL = try SharedSpaceValidator.validateLinkURL(payload.linkURL, limits: limits)
                guard op.baseItemRevision == draft.items[idx].revision else {
                    return fail("update_link revision mismatch")
                }
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].linkURL = validURL.absoluteString
                if let title = payload.title {
                    draft.items[idx].title = try SharedSpaceValidator.validateTitle(title, limits: limits)
                }
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .moveItem:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("move_item target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceMoveItemPayload.self, from: data)
                guard op.baseItemRevision == draft.items[idx].revision else {
                    return fail("move_item revision mismatch")
                }
                if draft.items[idx].zoneId != nil && payload.boardPosition != nil {
                    return fail("cannot move zoned item via move_item")
                }
                if let pos = payload.boardPosition, !pos.isValidCanvasFrame {
                    return fail("invalid board_position")
                }
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                if let p = payload.parentFolderId { draft.items[idx].parentFolderId = p }
                if let pos = payload.boardPosition { draft.items[idx].boardPosition = pos }
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .renameItem:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("rename_item target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceRenameItemPayload.self, from: data)
                let cleanTitle = try SharedSpaceValidator.validateTitle(payload.title, limits: limits)
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].title = cleanTitle
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .unpublishItem, .deleteItem:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("delete target missing or already deleted")
                }
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].deleted = true
                draft.items[idx].file?.availability = .unpublished
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .updateFileState:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("update_file_state target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceUpdateFileStatePayload.self, from: data)
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].file?.availability = payload.availability
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .updateFileVersion:
                guard let targetId = op.targetItemId,
                      let idx = draft.items.firstIndex(where: { $0.itemId == targetId }),
                      !draft.items[idx].deleted else {
                    return fail("update_file_version target missing or deleted")
                }
                guard op.baseItemRevision == draft.items[idx].revision else {
                    return fail("update_file_version revision mismatch")
                }
                let payload = try decoder.decode(SharedSpaceUpdateFileVersionPayload.self, from: data)
                let (nextRev, overflow) = draft.items[idx].revision.addingReportingOverflow(1)
                guard !overflow else { return fail("item revision overflow") }
                draft.items[idx].file?.sizeBytes = payload.sizeBytes
                draft.items[idx].file?.contentVersion = payload.contentVersion
                draft.items[idx].file?.sha256Hex = payload.sha256Hex
                draft.items[idx].file?.availability = .available
                draft.items[idx].revision = nextRev
                draft.items[idx].updatedAtMs = op.createdAtMs

            case .createZone:
                guard op.targetItemId == nil else {
                    return fail("create_zone must not set target_item_id")
                }
                let payload = try decoder.decode(SharedSpaceCreateZonePayload.self, from: data)
                try draft.createZone(
                    zoneId: payload.zoneId,
                    title: payload.title,
                    authorDeviceId: op.authorDeviceId,
                    boardPosition: payload.boardPosition
                )

            case .renameZone:
                guard op.targetItemId == nil else {
                    return fail("rename_zone must not set target_item_id")
                }
                let payload = try decoder.decode(SharedSpaceRenameZonePayload.self, from: data)
                guard let zone = draft.canvasZone(payload.zoneId),
                      payload.baseZoneRevision == zone.revision else {
                    return fail("rename_zone missing zone or revision mismatch")
                }
                try draft.renameZone(zoneId: payload.zoneId, newTitle: payload.title)

            case .moveZone:
                guard op.targetItemId == nil else {
                    return fail("move_zone must not set target_item_id")
                }
                let payload = try decoder.decode(SharedSpaceMoveZonePayload.self, from: data)
                guard let zone = draft.canvasZone(payload.zoneId),
                      payload.baseZoneRevision == zone.revision else {
                    return fail("move_zone missing zone or revision mismatch")
                }
                try draft.moveZone(zoneId: payload.zoneId, worldOrigin: payload.worldOrigin)

            case .dissolveZone:
                guard op.targetItemId == nil else {
                    return fail("dissolve_zone must not set target_item_id")
                }
                let payload = try decoder.decode(SharedSpaceDissolveZonePayload.self, from: data)
                guard let zone = draft.canvasZone(payload.zoneId),
                      payload.baseZoneRevision == zone.revision else {
                    return fail("dissolve_zone missing zone or revision mismatch")
                }
                try draft.dissolveZone(zoneId: payload.zoneId, updatedAtMs: op.createdAtMs)

            case .putItemInZone:
                guard let targetId = op.targetItemId,
                      let item = draft.items.first(where: { $0.itemId == targetId }),
                      !item.deleted else {
                    return fail("put_item_in_zone target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpacePutItemInZonePayload.self, from: data)
                guard item.spaceId == currentSpace.spaceId,
                      let zone = draft.canvasZone(payload.targetZoneId),
                      op.baseItemRevision == item.revision,
                      payload.baseTargetZoneRevision == zone.revision else {
                    return fail("put_item_in_zone revision or zone mismatch")
                }
                try draft.putItemInZone(
                    itemId: targetId,
                    targetZoneId: payload.targetZoneId,
                    targetWorldOrigin: payload.targetWorldOrigin,
                    updatedAtMs: op.createdAtMs
                )

            case .transferItemZone:
                guard let targetId = op.targetItemId,
                      let item = draft.items.first(where: { $0.itemId == targetId }),
                      !item.deleted else {
                    return fail("transfer_item_zone target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceTransferItemZonePayload.self, from: data)
                guard item.spaceId == currentSpace.spaceId,
                      payload.sourceZoneId != payload.targetZoneId,
                      op.baseItemRevision == item.revision,
                      item.zoneId == payload.sourceZoneId,
                      let srcZone = draft.canvasZone(payload.sourceZoneId),
                      let dstZone = draft.canvasZone(payload.targetZoneId),
                      payload.baseSourceZoneRevision == srcZone.revision,
                      payload.baseTargetZoneRevision == dstZone.revision else {
                    return fail("transfer_item_zone revision or zone mismatch")
                }
                try draft.transferItemZone(
                    itemId: targetId,
                    sourceZoneId: payload.sourceZoneId,
                    targetZoneId: payload.targetZoneId,
                    targetWorldOrigin: payload.targetWorldOrigin,
                    updatedAtMs: op.createdAtMs
                )

            case .extractItemFromZone:
                guard let targetId = op.targetItemId,
                      let item = draft.items.first(where: { $0.itemId == targetId }),
                      !item.deleted else {
                    return fail("extract_item_from_zone target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceExtractItemFromZonePayload.self, from: data)
                guard item.spaceId == currentSpace.spaceId,
                      op.baseItemRevision == item.revision,
                      item.zoneId == payload.sourceZoneId,
                      let srcZone = draft.canvasZone(payload.sourceZoneId),
                      payload.baseSourceZoneRevision == srcZone.revision else {
                    return fail("extract_item_from_zone revision or zone mismatch")
                }
                try draft.extractItemFromZone(
                    itemId: targetId,
                    sourceZoneId: payload.sourceZoneId,
                    targetWorldOrigin: payload.targetWorldOrigin,
                    updatedAtMs: op.createdAtMs
                )

            case .moveCanvasItem:
                guard let targetId = op.targetItemId,
                      let item = draft.items.first(where: { $0.itemId == targetId }),
                      !item.deleted else {
                    return fail("move_canvas_item target missing or deleted")
                }
                let payload = try decoder.decode(SharedSpaceMoveCanvasItemPayload.self, from: data)
                guard (payload.expectedZoneId != nil) == (payload.baseZoneRevision != nil),
                      item.spaceId == currentSpace.spaceId,
                      op.baseItemRevision == item.revision,
                      item.zoneId == payload.expectedZoneId else {
                    return fail("move_canvas_item revision or zone mismatch")
                }
                if let zid = payload.expectedZoneId {
                    guard let zone = draft.canvasZone(zid),
                          payload.baseZoneRevision == zone.revision else {
                        return fail("move_canvas_item zone revision mismatch")
                    }
                }
                try draft.moveCanvasItem(
                    itemId: targetId,
                    targetWorldOrigin: payload.targetWorldOrigin,
                    updatedAtMs: op.createdAtMs
                )

            case .setMemberRole, .revokeMember, .saveSpace, .extendExpiry, .closeSpace:
                return fail("space or membership change requires snapshot")
            }

            try draft.validateCanvas()
        } catch {
            return fail("\(error)")
        }

        var updatedSpace = draft.space
        updatedSpace.catalogRevision = nextCatalogRevision
        var newItems: [String: SpaceItem] = [:]
        var newDeleted = Set<String>()
        for item in draft.items {
            newItems[item.itemId] = item
            if item.deleted {
                newDeleted.insert(item.itemId)
            }
        }
        self.space = updatedSpace
        self.canvas = draft.canvas
        self.itemsById = newItems
        self.deletedItemIds = newDeleted
        self.lastSequence = seq
        self.appliedOpIds.insert(op.opId)
        self.appliedOpDigests[op.opId] = canonicalBytes
        return .applied
    }

    var visibleItems: [SpaceItem] {
        itemsById.values.filter { !$0.deleted }.sorted { $0.createdAtMs < $1.createdAtMs }
    }
}
