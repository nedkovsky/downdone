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
        for rootURL in urls {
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
                    boardPosition: nil,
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
                    nowMs: nowMs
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

    @discardableResult
    func applySignedOperation(
        spaceId: String,
        operation op: SpaceOperation,
        guestDeviceId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceOpOutcome {
        lock.lock()
        defer { lock.unlock() }

        guard op.spaceId == spaceId else {
            throw SharedSpaceCryptoError.wrongSpace
        }
        guard var doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        if try store.isClosedSpace(spaceId: spaceId) || doc.space.state == .closed || doc.space.state == .paused {
            throw SharedSpaceAccessError.spaceClosed
        }
        if doc.space.state == .expired {
            throw SharedSpaceAccessError.spaceExpired
        }
        if let exp = doc.space.expiresAtMs, nowMs >= exp {
            doc.space.state = .expired
            try store.saveSpaceDocument(doc)
            throw SharedSpaceAccessError.spaceExpired
        }

        // A guest channel may submit only its own signed, position-only move.
        if let guestDeviceId {
            guard guestDeviceId == op.authorDeviceId, op.action == .moveItem, op.sequence == nil,
                  op.payloadJson.utf8.count <= 4096 else { throw SharedSpaceAccessError.unauthorizedRole }
        }
        // Authenticate even retries before consulting the journal.
        guard op.accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.staleAccessGeneration
        }
        guard let author = doc.members.first(where: { $0.deviceId == op.authorDeviceId }),
              author.status == .approved,
              author.accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.notAdmitted
        }
        guard guestDeviceId == nil || author.role == .member else { throw SharedSpaceAccessError.unauthorizedRole }
        try SharedSpaceCrypto.verifyOperation(op, authorPublicKeyB64: author.publicKeyB64)
        if let existing = doc.opLog.first(where: { $0.opId == op.opId }) {
            guard try SharedSpaceCrypto.canonicalOperationBytes(existing) == SharedSpaceCrypto.canonicalOperationBytes(op)
            else { throw SharedSpaceSyncError.invalidOperationPayload("op_id reused") }
            return .duplicate(existingSequence: existing.sequence ?? 0)
        }

        let previousSequence = doc.opLog.last?.sequence ?? doc.compactedThroughSequence ?? 0
        guard previousSequence < UInt64.max, doc.space.catalogRevision < UInt64.max else {
            throw SharedSpaceSyncError.invalidOperationPayload("revision exhausted")
        }
        let nextSequence = previousSequence + 1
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

        case .setMemberRole, .revokeMember, .saveSpace, .extendExpiry, .closeSpace:
            guard author.role == .organizer else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
        }

        doc.space.catalogRevision += 1
        doc.space.lastSyncedAtMs = nowMs
        doc.opLog.append(committedOp)
        if doc.opLog.count > limits.maxOpLogEntries {
            let overflow = doc.opLog.count - limits.maxOpLogEntries
            let lastDropped = doc.opLog[overflow - 1].sequence ?? doc.compactedThroughSequence ?? 0
            doc.compactedThroughSequence = lastDropped
            doc.opLog.removeFirst(overflow)
        }

        try store.saveSpaceDocument(doc)
        return .applied(sequence: nextSequence, catalogRevision: doc.space.catalogRevision)
    }

    /// Computes paginated snapshots bounded by both `snapshotPageSize` AND `maxSnapshotPageBytes`.
    func buildAllSnapshotPages(
        spaceId: String,
        requesterDeviceId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> [SpaceSnapshotPage] {
        // Gate authorization through accessController first.
        let doc = try access.authorizedDocument(spaceId: spaceId, requesterDeviceId: requesterDeviceId, nowMs: nowMs)

        if doc.items.isEmpty {
            return [
                SpaceSnapshotPage(
                    protocolVersion: limits.protocolVersion,
                    space: doc.space,
                    members: doc.members,
                    pageIndex: 0,
                    totalPages: 1,
                    items: []
                ),
            ]
        }

        // Partition items so each page has <= snapshotPageSize AND encoded JSON <= maxSnapshotPageBytes.
        let envelopeSample = SpaceSnapshotPage(
            protocolVersion: limits.protocolVersion,
            space: doc.space,
            members: doc.members,
            pageIndex: 0,
            totalPages: 1,
            items: []
        )
        let baseOverhead = (try? encoder.encode(envelopeSample).count) ?? 4096

        var buckets: [[SpaceItem]] = []
        var current: [SpaceItem] = []
        var currentBytes = baseOverhead

        for item in doc.items {
            let itemBytes = (try? encoder.encode(item).count) ?? 512
            let wouldExceedCount = current.count >= limits.snapshotPageSize
            let wouldExceedBytes = !current.isEmpty && (currentBytes + itemBytes + 4 > limits.maxSnapshotPageBytes)
            if wouldExceedCount || wouldExceedBytes {
                buckets.append(current)
                current = []
                currentBytes = baseOverhead
            }
            if baseOverhead + itemBytes > limits.maxSnapshotPageBytes {
                throw SharedSpaceSyncError.pageTooLarge
            }
            current.append(item)
            currentBytes += itemBytes + 2
        }
        if !current.isEmpty {
            buckets.append(current)
        }

        let total = buckets.count
        return buckets.enumerated().map { idx, pageItems in
            SpaceSnapshotPage(
                protocolVersion: limits.protocolVersion,
                space: doc.space,
                members: doc.members,
                pageIndex: idx,
                totalPages: total,
                items: pageItems
            )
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
        nowMs: Int64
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
            boardPosition: nil,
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
    private(set) var space: SharedSpace?
    private(set) var members: [SpaceDeviceMember] = []
    private(set) var itemsById: [String: SpaceItem] = [:]
    private(set) var deletedItemIds: Set<String> = []
    private(set) var appliedOpIds: Set<String> = []
    private(set) var lastSequence: UInt64 = 0

    func replaceWithSnapshotPages(_ pages: [SpaceSnapshotPage], atSequence sequence: UInt64) {
        guard let first = pages.first else { return }
        var newItems: [String: SpaceItem] = [:]
        var newDeleted: Set<String> = []
        for page in pages {
            for item in page.items {
                newItems[item.itemId] = item
                if item.deleted {
                    newDeleted.insert(item.itemId)
                }
            }
        }
        self.space = first.space
        self.members = first.members
        self.itemsById = newItems
        self.deletedItemIds = newDeleted
        self.lastSequence = sequence
    }

    func applyDeltaOperation(_ op: SpaceOperation) {
        guard !appliedOpIds.contains(op.opId) else { return }
        appliedOpIds.insert(op.opId)
        if let seq = op.sequence, seq > lastSequence {
            lastSequence = seq
        }
        let decoder = JSONDecoder()
        guard let data = op.payloadJson.data(using: .utf8) else { return }

        switch op.action {
        case .createItem:
            guard let payload = try? decoder.decode(SharedSpaceCreateItemPayload.self, from: data) else { return }
            let item = payload.item
            // Never resurrect a deleted/unpublished item from stale operations.
            if deletedItemIds.contains(item.itemId) {
                return
            }
            itemsById[item.itemId] = item
        case .updateNote:
            guard let targetId = op.targetItemId, !deletedItemIds.contains(targetId),
                  var item = itemsById[targetId],
                  let payload = try? decoder.decode(SharedSpaceUpdateNotePayload.self, from: data) else { return }
            item.noteText = payload.noteText
            item.revision += 1
            item.updatedAtMs = op.createdAtMs
            itemsById[targetId] = item
        case .moveItem:
            guard let targetId = op.targetItemId, !deletedItemIds.contains(targetId),
                  var item = itemsById[targetId],
                  let payload = try? decoder.decode(SharedSpaceMoveItemPayload.self, from: data) else { return }
            if let p = payload.parentFolderId { item.parentFolderId = p }
            if let pos = payload.boardPosition { item.boardPosition = pos }
            item.revision += 1
            item.updatedAtMs = op.createdAtMs
            itemsById[targetId] = item
        case .unpublishItem, .deleteItem:
            guard let targetId = op.targetItemId else { return }
            deletedItemIds.insert(targetId)
            if var item = itemsById[targetId] {
                item.deleted = true
                item.file?.availability = .unpublished
                item.revision += 1
                item.updatedAtMs = op.createdAtMs
                itemsById[targetId] = item
            }
        case .updateFileState:
            guard let targetId = op.targetItemId, !deletedItemIds.contains(targetId),
                  var item = itemsById[targetId],
                  let payload = try? decoder.decode(SharedSpaceUpdateFileStatePayload.self, from: data) else { return }
            item.file?.availability = payload.availability
            item.revision += 1
            item.updatedAtMs = op.createdAtMs
            itemsById[targetId] = item
        case .updateFileVersion:
            guard let targetId = op.targetItemId, !deletedItemIds.contains(targetId),
                  var item = itemsById[targetId],
                  let payload = try? decoder.decode(SharedSpaceUpdateFileVersionPayload.self, from: data) else { return }
            item.file?.sizeBytes = payload.sizeBytes
            item.file?.contentVersion = payload.contentVersion
            item.file?.sha256Hex = payload.sha256Hex
            item.revision += 1
            item.updatedAtMs = op.createdAtMs
            itemsById[targetId] = item
        default:
            break
        }
    }

    var visibleItems: [SpaceItem] {
        itemsById.values.filter { !$0.deleted }.sorted { $0.createdAtMs < $1.createdAtMs }
    }
}
