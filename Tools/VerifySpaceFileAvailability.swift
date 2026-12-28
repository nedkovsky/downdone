import CryptoKit
import Foundation

// MARK: - Fixture Models

private struct FixtureFile: Decodable {
    let version: Int
    let nowMs: Int64
    let baseSpace: SharedSpace
    let baseMembers: [SpaceDeviceMember]
    let baseFileItem: SpaceItem
    let staticVectors: [StaticVector]
    let sessionScenarios: [SessionScenario]

    enum CodingKeys: String, CodingKey {
        case version
        case nowMs = "now_ms"
        case baseSpace = "base_space"
        case baseMembers = "base_members"
        case baseFileItem = "base_file_item"
        case staticVectors = "static_vectors"
        case sessionScenarios = "session_scenarios"
    }
}

private struct SpaceOverride: Codable {
    let state: SpaceState?
    let expiresAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case state
        case expiresAtMs = "expires_at_ms"
    }
}

private struct MemberOverride: Codable {
    let deviceId: String
    let status: MembershipStatus?
    let role: SpaceRole?
    let accessGeneration: UInt64?

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case status
        case role
        case accessGeneration = "access_generation"
    }
}

private struct ItemOverride: Decodable {
    let itemId: String?
    let spaceId: String?
    let kind: SpaceItemKind?
    let authorDeviceId: String?
    let noteText: String?
    let linkUrl: String?
    let deleted: Bool?
    let clearFile: Bool
    let fileAvailability: SpaceFileAvailability?
    let fileSourceDeviceId: String?
    let fileContentVersion: String?

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case spaceId = "space_id"
        case kind
        case authorDeviceId = "author_device_id"
        case noteText = "note_text"
        case linkUrl = "link_url"
        case deleted
        case file
        case fileAvailability = "file_availability"
        case fileSourceDeviceId = "file_source_device_id"
        case fileContentVersion = "file_content_version"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemId = try c.decodeIfPresent(String.self, forKey: .itemId)
        spaceId = try c.decodeIfPresent(String.self, forKey: .spaceId)
        kind = try c.decodeIfPresent(SpaceItemKind.self, forKey: .kind)
        authorDeviceId = try c.decodeIfPresent(String.self, forKey: .authorDeviceId)
        noteText = try c.decodeIfPresent(String.self, forKey: .noteText)
        linkUrl = try c.decodeIfPresent(String.self, forKey: .linkUrl)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted)
        if c.contains(.file) {
            clearFile = try c.decodeNil(forKey: .file)
        } else {
            clearFile = false
        }
        fileAvailability = try c.decodeIfPresent(SpaceFileAvailability.self, forKey: .fileAvailability)
        fileSourceDeviceId = try c.decodeIfPresent(String.self, forKey: .fileSourceDeviceId)
        fileContentVersion = try c.decodeIfPresent(String.self, forKey: .fileContentVersion)
    }
}

private struct ExpectedResolution: Codable {
    let effectiveAvailability: SpaceFileAvailability?
    let verificationState: SpaceFileVerificationState
    let failedHealth: SharedSpaceBindingHealth?
    let reason: SpaceFileAvailabilityReason
    let canRequestDownload: Bool

    enum CodingKeys: String, CodingKey {
        case effectiveAvailability = "effective_availability"
        case verificationState = "verification_state"
        case failedHealth = "failed_health"
        case reason
        case canRequestDownload = "can_request_download"
    }
}

private struct StaticVector: Decodable {
    let id: String
    let description: String
    let spaceClosed: Bool
    let spaceOverride: SpaceOverride?
    let memberOverrides: [MemberOverride]?
    let itemOverride: ItemOverride?
    let requesterDeviceId: String
    let organizerOnline: Bool
    let ownerSession: SpaceOwnerConnectionSession?
    let verificationReport: SpaceFileVerificationReport?
    let expected: ExpectedResolution

    enum CodingKeys: String, CodingKey {
        case id
        case description
        case spaceClosed = "space_closed"
        case spaceOverride = "space_override"
        case memberOverrides = "member_overrides"
        case itemOverride = "item_override"
        case requesterDeviceId = "requester_device_id"
        case organizerOnline = "organizer_online"
        case ownerSession = "owner_session"
        case verificationReport = "verification_report"
        case expected
    }
}

private struct ScenarioItem: Codable {
    let itemId: String
    let kind: SpaceItemKind
    let ownerDeviceId: String
    let contentVersion: String?

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case kind
        case ownerDeviceId = "owner_device_id"
        case contentVersion = "content_version"
    }
}

private struct ScenarioStep: Codable {
    let op: String
    let online: Bool?
    let ownerDeviceId: String?
    let deviceId: String?
    let connectionId: String?
    let accessGeneration: UInt64?
    let expectedOk: Bool?
    let senderDeviceId: String?
    let itemId: String?
    let contentVersion: String?
    let checkSequence: UInt64?
    let health: SharedSpaceBindingHealth?
    let bindingFingerprint: String?
    let expectedBindingId: String?
    let expectedOutcome: String?
    let requesterDeviceId: String?
    let expectedAvailability: SpaceFileAvailability?
    let expectedState: SpaceFileVerificationState?
    let expectedReason: SpaceFileAvailabilityReason?
    let expectedCanDownload: Bool?

    enum CodingKeys: String, CodingKey {
        case op
        case online
        case ownerDeviceId = "owner_device_id"
        case deviceId = "device_id"
        case connectionId = "connection_id"
        case accessGeneration = "access_generation"
        case expectedOk = "expected_ok"
        case senderDeviceId = "sender_device_id"
        case itemId = "item_id"
        case contentVersion = "content_version"
        case checkSequence = "check_sequence"
        case health
        case bindingFingerprint = "binding_fingerprint"
        case expectedBindingId = "expected_binding_id"
        case expectedOutcome = "expected_outcome"
        case requesterDeviceId = "requester_device_id"
        case expectedAvailability = "expected_availability"
        case expectedState = "expected_state"
        case expectedReason = "expected_reason"
        case expectedCanDownload = "expected_can_download"
    }
}

private struct SessionScenario: Codable {
    let id: String
    let description: String
    let accessGeneration: UInt64
    let items: [ScenarioItem]
    let steps: [ScenarioStep]

    enum CodingKeys: String, CodingKey {
        case id
        case description
        case accessGeneration = "access_generation"
        case items
        case steps
    }
}

// MARK: - Helpers

private final class CheckState: @unchecked Sendable {
    private let lock = NSLock()
    private var passed = 0
    private var failed = 0

    func record(_ condition: Bool, _ label: String) {
        lock.lock()
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL: \(label)")
        }
        lock.unlock()
    }

    var counts: (passed: Int, failed: Int) {
        lock.withLock { (passed, failed) }
    }

    func recordFailure(_ label: String) {
        record(false, label)
    }
}

private let checkState = CheckState()

private func check(_ condition: Bool, _ label: String) {
    checkState.record(condition, label)
}

private func makeItem(
    base: SpaceItem,
    id: String,
    kind: SpaceItemKind,
    ownerId: String,
    contentVersion: String?
) -> SpaceItem {
    var file: SpaceFileMetadata? = nil
    if kind == .file {
        var meta = base.file!
        meta = SpaceFileMetadata(
            sourceDeviceId: ownerId,
            displayName: "\(id).bin",
            relativePath: "\(id).bin",
            sizeBytes: meta.sizeBytes,
            mimeType: meta.mimeType,
            contentVersion: contentVersion ?? "v1",
            sha256Hex: nil,
            availability: .available,
            thumbnailRef: nil,
            thumbnailWidth: nil,
            thumbnailHeight: nil,
            thumbnailBytes: nil
        )
        file = meta
    }
    return SpaceItem(
        itemId: id,
        spaceId: base.spaceId,
        kind: kind,
        authorDeviceId: ownerId,
        parentFolderId: nil,
        title: id,
        noteText: kind == .note ? "note text" : nil,
        linkURL: kind == .link ? "https://example.com" : nil,
        file: file,
        boardPosition: nil,
        zoneId: nil,
        revision: 1,
        createdAtMs: base.createdAtMs,
        updatedAtMs: base.updatedAtMs,
        deleted: false
    )
}

private final class InMemoryReadStream: SpaceFileReadStream {
    let data: Data
    var offset: Int = 0
    var failOnRead: SpaceFileSourceError?
    var handleStats: [SpaceFileStat]
    var handleStatIndex = 0
    var onMaxChunk: (Int) -> Void

    init(
        data: Data,
        handleStats: [SpaceFileStat],
        failOnRead: SpaceFileSourceError?,
        onMaxChunk: @escaping (Int) -> Void
    ) {
        self.data = data
        self.handleStats = handleStats
        self.failOnRead = failOnRead
        self.onMaxChunk = onMaxChunk
    }

    func statHandle() throws -> SpaceFileStat {
        let idx = min(handleStatIndex, handleStats.count - 1)
        handleStatIndex += 1
        return handleStats[idx]
    }

    func readChunk(maxBytes: Int) throws -> Data {
        onMaxChunk(maxBytes)
        if let err = failOnRead {
            throw err
        }
        if offset >= data.count {
            return Data()
        }
        let end = min(data.count, offset + maxBytes)
        let slice = data[offset..<end]
        offset = end
        return Data(slice)
    }

    func close() {}
}

private final class ControlledFileSource: SpaceLocalFileSource, @unchecked Sendable {
    private let lock = NSLock()
    var mountExists = true
    var pathStats: [SpaceFileStat]
    var pathStatIndex = 0
    var handleStats: [SpaceFileStat]
    var data: Data
    var failOnStat: SpaceFileSourceError?
    var failOnOpen: SpaceFileSourceError?
    var failOnRead: SpaceFileSourceError?
    var totalCalls = 0
    var maxChunkRequested = 0

    init(
        data: Data,
        pathStats: [SpaceFileStat],
        handleStats: [SpaceFileStat]? = nil,
        failOnStat: SpaceFileSourceError? = nil,
        failOnOpen: SpaceFileSourceError? = nil,
        failOnRead: SpaceFileSourceError? = nil
    ) {
        self.data = data
        self.pathStats = pathStats
        self.handleStats = handleStats ?? pathStats
        self.failOnStat = failOnStat
        self.failOnOpen = failOnOpen
        self.failOnRead = failOnRead
    }

    func volumeMountExists(forLocalPath path: String) -> Bool {
        lock.withLock {
            totalCalls += 1
            return mountExists
        }
    }

    func stat(path: String) throws -> SpaceFileStat {
        try lock.withLock {
            totalCalls += 1
            if let err = failOnStat { throw err }
            let idx = min(pathStatIndex, pathStats.count - 1)
            pathStatIndex += 1
            return pathStats[idx]
        }
    }

    func openForReading(path: String) throws -> any SpaceFileReadStream {
        try lock.withLock {
            totalCalls += 1
            if let err = failOnOpen { throw err }
            return InMemoryReadStream(
                data: data,
                handleStats: handleStats,
                failOnRead: failOnRead,
                onMaxChunk: { [weak self] maxBytes in
                    guard let self else { return }
                    self.lock.withLock {
                        if maxBytes > self.maxChunkRequested {
                            self.maxChunkRequested = maxBytes
                        }
                    }
                }
            )
        }
    }
}

private func sha256Hex(_ data: Data) -> String {
    P2PCrypto.bytesToHex(Data(SHA256.hash(data: data))).lowercased()
}

private func fileStatOnDisk(at url: URL) throws -> (size: UInt64, modMs: Int64, date: Date) {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    let date = (attrs[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
    let modMs = Int64(date.timeIntervalSince1970 * 1000)
    return (size, modMs, date)
}

private func runFixtureVectors() throws {
    let fixtureURL = URL(fileURLWithPath: "fixtures/stage7/space-file-availability-vectors.json")
    let data = try Data(contentsOf: fixtureURL)
    let fixture = try JSONDecoder().decode(FixtureFile.self, from: data)
    check(fixture.version == 1, "fixture version is 1")

    for vec in fixture.staticVectors {
        var space = fixture.baseSpace
        if let ov = vec.spaceOverride {
            if let s = ov.state { space.state = s }
            if let e = ov.expiresAtMs { space.expiresAtMs = e }
        }
        var members = fixture.baseMembers
        if let movs = vec.memberOverrides {
            for mov in movs {
                if let idx = members.firstIndex(where: { $0.deviceId == mov.deviceId }) {
                    if let s = mov.status { members[idx].status = s }
                    if let r = mov.role { members[idx].role = r }
                    if let g = mov.accessGeneration { members[idx].accessGeneration = g }
                }
            }
        }
        let b = fixture.baseFileItem
        var fileMeta: SpaceFileMetadata? = b.file
        var itemId = b.itemId
        var spaceId = b.spaceId
        var kind = b.kind
        var authorId = b.authorDeviceId
        var noteText = b.noteText
        var linkURL = b.linkURL
        var deleted = b.deleted

        if let iov = vec.itemOverride {
            if let v = iov.itemId { itemId = v }
            if let v = iov.spaceId { spaceId = v }
            if let v = iov.kind { kind = v }
            if let v = iov.authorDeviceId { authorId = v }
            if let v = iov.noteText { noteText = v }
            if let v = iov.linkUrl { linkURL = v }
            if let v = iov.deleted { deleted = v }
            if iov.clearFile {
                fileMeta = nil
            } else if var fm = fileMeta {
                if let v = iov.fileAvailability { fm.availability = v }
                if let v = iov.fileSourceDeviceId {
                    fm = SpaceFileMetadata(
                        sourceDeviceId: v,
                        displayName: fm.displayName,
                        relativePath: fm.relativePath,
                        sizeBytes: fm.sizeBytes,
                        mimeType: fm.mimeType,
                        contentVersion: fm.contentVersion,
                        sha256Hex: fm.sha256Hex,
                        availability: fm.availability,
                        thumbnailRef: fm.thumbnailRef,
                        thumbnailWidth: fm.thumbnailWidth,
                        thumbnailHeight: fm.thumbnailHeight,
                        thumbnailBytes: fm.thumbnailBytes
                    )
                }
                if let v = iov.fileContentVersion { fm.contentVersion = v }
                fileMeta = fm
            }
        }
        let item = SpaceItem(
            itemId: itemId,
            spaceId: spaceId,
            kind: kind,
            authorDeviceId: authorId,
            parentFolderId: nil,
            title: itemId,
            noteText: noteText,
            linkURL: linkURL,
            file: fileMeta,
            boardPosition: nil,
            zoneId: nil,
            revision: b.revision,
            createdAtMs: b.createdAtMs,
            updatedAtMs: b.updatedAtMs,
            deleted: deleted
        )
        let doc = SharedSpaceDocument(
            space: space,
            members: members,
            items: [item],
            opLog: [],
            invites: []
        )
        let index = SpaceFileCatalogIndex(document: doc, spaceClosed: vec.spaceClosed)
        let tracker = SharedSpaceFileAvailabilityTracker(organizerOnline: vec.organizerOnline)
        if let sess = vec.ownerSession {
            _ = tracker.markOwnerConnected(
                ownerDeviceId: sess.ownerDeviceId,
                connectionId: sess.connectionId,
                accessGeneration: sess.accessGeneration,
                nowMs: sess.connectedAtMs
            )
        }
        if let rep = vec.verificationReport {
            _ = tracker.recordVerificationResult(
                rep,
                authenticatedSenderDeviceId: rep.ownerDeviceId,
                in: index,
                nowMs: fixture.nowMs
            )
        }
        let actual = tracker.evaluate(
            itemId: item.itemId,
            in: index,
            requesterDeviceId: vec.requesterDeviceId,
            organizerOnline: vec.organizerOnline,
            nowMs: fixture.nowMs
        )
        if actual.canRequestDownload {
            var removed = doc
            removed.items.removeAll()
            check(!tracker.evaluate(item: item, in: removed, requesterDeviceId: vec.requesterDeviceId,
                                    nowMs: fixture.nowMs).canRequestDownload, "removed item overrides cached item")
            tracker.invalidateBinding(ownerDeviceId: "unrelated-owner", itemId: item.itemId)
            check(tracker.evaluate(itemId: item.itemId, in: index, requesterDeviceId: vec.requesterDeviceId,
                                   nowMs: fixture.nowMs).canRequestDownload, "ignore unrelated invalidation")
            tracker.setOrganizerOnline(false)
            check(!tracker.evaluate(itemId: item.itemId, in: index, requesterDeviceId: vec.requesterDeviceId,
                                    organizerOnline: true, nowMs: fixture.nowMs).canRequestDownload,
                  "offline tracker overrides stale online hint")
        }
        check(
            actual.effectiveAvailability == vec.expected.effectiveAvailability
                && actual.verificationState == vec.expected.verificationState
                && actual.failedHealth == vec.expected.failedHealth
                && actual.reason == vec.expected.reason
                && actual.canRequestDownload == vec.expected.canRequestDownload,
            "static vector \(vec.id): got \(actual)"
        )
    }

    for sc in fixture.sessionScenarios {
        var space = fixture.baseSpace
        space.accessGeneration = sc.accessGeneration
        var members = fixture.baseMembers
        for i in members.indices {
            members[i].accessGeneration = sc.accessGeneration
        }
        var items = sc.items.map {
            makeItem(
                base: fixture.baseFileItem,
                id: $0.itemId,
                kind: $0.kind,
                ownerId: $0.ownerDeviceId,
                contentVersion: $0.contentVersion
            )
        }
        let tracker = SharedSpaceFileAvailabilityTracker(organizerOnline: false)
        for (stepIdx, step) in sc.steps.enumerated() {
            let index = SpaceFileCatalogIndex(
                document: SharedSpaceDocument(space: space, members: members, items: items, opLog: [], invites: []),
                spaceClosed: false
            )
            switch step.op {
            case "set_organizer_online":
                tracker.setOrganizerOnline(step.online ?? false)
            case "connect":
                let ok = tracker.markOwnerConnected(
                    ownerDeviceId: step.ownerDeviceId!,
                    connectionId: step.connectionId!,
                    accessGeneration: step.accessGeneration!,
                    nowMs: fixture.nowMs
                )
                check(ok == step.expectedOk, "scenario \(sc.id) step \(stepIdx) connect")
            case "disconnect":
                let ok = tracker.markOwnerDisconnected(
                    ownerDeviceId: step.ownerDeviceId!,
                    connectionId: step.connectionId
                )
                check(ok == step.expectedOk, "scenario \(sc.id) step \(stepIdx) disconnect")
            case "report":
                let rep = SpaceFileVerificationReport(
                    spaceId: space.spaceId,
                    itemId: step.itemId!,
                    ownerDeviceId: step.ownerDeviceId!,
                    contentVersion: step.contentVersion!,
                    connectionId: step.connectionId!,
                    accessGeneration: step.accessGeneration!,
                    checkSequence: step.checkSequence!,
                    health: step.health!,
                    checkedAtMs: fixture.nowMs,
                    bindingFingerprint: step.bindingFingerprint
                )
                let outcome = tracker.recordVerificationResult(
                    rep,
                    authenticatedSenderDeviceId: step.senderDeviceId!,
                    in: index,
                    expectedBindingId: step.expectedBindingId,
                    nowMs: fixture.nowMs
                )
                let actualStr: String
                switch outcome {
                case .accepted: actualStr = "accepted"
                case .rejected(let r): actualStr = r.rawValue
                }
                check(actualStr == step.expectedOutcome, "scenario \(sc.id) step \(stepIdx) report: expected \(step.expectedOutcome ?? "nil") got \(actualStr)")
            case "evaluate":
                let res = tracker.evaluate(
                    itemId: step.itemId!,
                    in: index,
                    requesterDeviceId: step.requesterDeviceId!,
                    expectedBindingId: step.expectedBindingId,
                    nowMs: fixture.nowMs
                )
                check(
                    res.effectiveAvailability == step.expectedAvailability
                        && res.verificationState == step.expectedState
                        && res.reason == step.expectedReason
                        && res.canRequestDownload == step.expectedCanDownload,
                    "scenario \(sc.id) step \(stepIdx) evaluate: got \(res)"
                )
            case "bump_item_version":
                if let idx = items.firstIndex(where: { $0.itemId == step.itemId }) {
                    items[idx].file?.contentVersion = step.contentVersion!
                }
            case "bump_access_generation":
                space.accessGeneration = step.accessGeneration!
                for i in members.indices where members[i].status == .approved {
                    members[i].accessGeneration = step.accessGeneration!
                }
            case "revoke_member":
                if let idx = members.firstIndex(where: { $0.deviceId == step.deviceId }) {
                    members[idx].status = .revoked
                }
            default:
                check(false, "unknown op \(step.op)")
            }
        }
    }
    print("OK: fixture vectors (\(fixture.staticVectors.count) static, \(fixture.sessionScenarios.count) scenarios)")
}

private func runDiskAndEngineTests(tempDir: URL) throws {
    let storeDir = tempDir.appendingPathComponent("store", isDirectory: true)
    let srcDir = tempDir.appendingPathComponent("owner-src", isDirectory: true)
    let dstDir = tempDir.appendingPathComponent("dst", isDirectory: true)
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

    let store = try SharedSpaceStore(directoryURL: storeDir)
    let access = SharedSpaceAccessController(store: store)
    let sync = SharedSpaceSyncEngine(store: store, access: access)
    let transfer = SharedSpaceTransferEngine(store: store)

    let orgKeyStore = InMemorySharedSpaceKeyStore()
    let ownerKeyStore = InMemorySharedSpaceKeyStore()
    let viewerKeyStore = InMemorySharedSpaceKeyStore()
    let orgId = try SharedSpaceDeviceIdentity.loadOrCreate(using: orgKeyStore)
    let ownerId = try SharedSpaceDeviceIdentity.loadOrCreate(using: ownerKeyStore)
    let viewerId = try SharedSpaceDeviceIdentity.loadOrCreate(using: viewerKeyStore)

    let nowMs: Int64 = 1_700_000_000_000
    let created = try access.createSpace(
        title: "S41 Disk",
        mode: .folder,
        organizerIdentity: orgId,
        organizerDisplayName: "Organizer",
        nowMs: nowMs
    )
    let spaceId = created.document.space.spaceId
    let invite = created.inviteLink
    _ = try access.submitJoinRequest(
        spaceId: spaceId, inviteId: invite.inviteId, providedSecretHashHex: invite.inviteSecretHashHex,
        deviceId: ownerId.deviceId, publicKeyB64: ownerId.publicKeyB64, displayName: "Owner",
        isTemporaryGuest: false, nowMs: nowMs + 1
    )
    _ = try access.admitPendingMember(
        spaceId: spaceId, actorDeviceId: orgId.deviceId, targetDeviceId: ownerId.deviceId,
        assignedRole: .member, nowMs: nowMs + 2
    )
    _ = try access.submitJoinRequest(
        spaceId: spaceId, inviteId: invite.inviteId, providedSecretHashHex: invite.inviteSecretHashHex,
        deviceId: viewerId.deviceId, publicKeyB64: viewerId.publicKeyB64, displayName: "Viewer",
        isTemporaryGuest: false, nowMs: nowMs + 3
    )
    _ = try access.admitPendingMember(
        spaceId: spaceId, actorDeviceId: orgId.deviceId, targetDeviceId: viewerId.deviceId,
        assignedRole: .viewer, nowMs: nowMs + 4
    )

    let fileURL = srcDir.appendingPathComponent("alpha.bin")
    let origBytes = Data((0..<8192).map { UInt8(($0 * 13 + 7) & 0xff) })
    try origBytes.write(to: fileURL)
    let origSha = sha256Hex(origBytes)

    let (reportPub, ops) = try sync.prepareLocalPublish(
        spaceId: spaceId, identity: ownerId, urls: [fileURL], nowMs: nowMs + 10
    )
    for op in ops {
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs + 11)
    }
    var binding = reportPub.createdBindings[0]
    binding = try transfer.cacheBindingSha256(spaceId: spaceId, itemId: binding.itemId)

    let docPath = storeDir.appendingPathComponent("spaces/\(spaceId).json")
    let docBytesBefore = try Data(contentsOf: docPath)
    let doc = try store.loadSpaceDocument(spaceId: spaceId)!
    let fileItem = doc.items.first(where: { $0.itemId == binding.itemId })!
    let index = SpaceFileCatalogIndex(document: doc, spaceClosed: false)

    // 1. Stored available without verification -> verificationPending (NEVER grants!)
    let tracker = SharedSpaceFileAvailabilityTracker(organizerOnline: true)
    check(tracker.markOwnerConnected(ownerDeviceId: ownerId.deviceId, connectionId: "conn-1", accessGeneration: doc.space.accessGeneration, nowMs: nowMs + 20), "owner connected")

    let prepPending = try transfer.prepareDownload(
        spaceId: spaceId, itemId: fileItem.itemId, requesterDeviceId: viewerId.deviceId,
        availabilityTracker: tracker, nowMs: nowMs + 21
    )
    check(prepPending.reason == .verificationPending && !prepPending.canRequestDownload, "stored available without verification is pending")

    var pendingRejected = false
    do {
        _ = try transfer.issueVerifiedTransferGrant(
            spaceId: spaceId, itemId: fileItem.itemId, requesterDeviceId: viewerId.deviceId,
            availabilityTracker: tracker, organizerIdentity: orgId, nowMs: nowMs + 22
        )
    } catch SharedSpaceTransferError.verificationPending {
        pendingRejected = true
    }
    check(pendingRejected, "issueVerifiedTransferGrant rejects pending file")

    // 2. Owner verifies original on disk -> report accepted -> verified grant -> direct transfer succeeds
    let checkOut = transfer.verifyAndReportLocalOriginal(
        spaceId: spaceId, item: fileItem, localDeviceId: ownerId.deviceId,
        binding: binding, connectionId: "conn-1", accessGeneration: doc.space.accessGeneration,
        checkSequence: 1, currentVolumeId: binding.volumeIdentifier, nowMs: nowMs + 23
    )
    guard case let .checked(verReport, verDetail) = checkOut else {
        check(false, "expected checked outcome")
        return
    }
    check(verDetail.health == .available && verDetail.verifiedSha256 == origSha, "disk verify succeeded with matching SHA-256")
    let repJson = String(data: try JSONEncoder().encode(verReport), encoding: .utf8)!
    check(
        !repJson.contains(binding.localPath)
            && !repJson.contains(binding.volumeIdentifier)
            && !repJson.contains(binding.volumeName)
            && !repJson.contains("local_path")
            && !repJson.contains("volume_identifier")
            && !repJson.contains("bookmark_b64"),
        "verification report leaks no local path, volume, or bookmark"
    )
    let applyOk = tracker.recordVerificationResult(
        verReport, authenticatedSenderDeviceId: ownerId.deviceId, in: index,
        expectedBindingId: binding.bindingFingerprint, nowMs: nowMs + 24
    )
    check(applyOk == .accepted(verReport), "tracker accepts owner verification report")

    let resJson = String(data: try JSONEncoder().encode(
        tracker.evaluate(itemId: fileItem.itemId, in: index, requesterDeviceId: viewerId.deviceId, expectedBindingId: binding.bindingFingerprint, nowMs: nowMs + 24)
    ), encoding: .utf8)!
    check(!resJson.contains(binding.localPath) && !resJson.contains("local_path"), "resolution leaks no local path")

    let verifiedGrant = try transfer.issueVerifiedTransferGrant(
        spaceId: spaceId, itemId: fileItem.itemId, requesterDeviceId: viewerId.deviceId,
        availabilityTracker: tracker, expectedBindingId: binding.bindingFingerprint,
        organizerIdentity: orgId, nowMs: nowMs + 25
    )
    var deniedMetadata = fileItem.file!
    deniedMetadata.availability = .accessDenied
    do {
        _ = try transfer.executeDirectTransfer(
            grant: verifiedGrant, organizerPublicKeyB64: orgId.publicKeyB64,
            expectedSpaceId: spaceId, expectedAccessGeneration: doc.space.accessGeneration,
            expectedRequesterDeviceId: viewerId.deviceId, ownerBinding: binding,
            fileMetadata: deniedMetadata, destinationDirectory: dstDir, nowProvider: { nowMs + 26 }
        )
        check(false, "previous grant must not override access denial")
    } catch SharedSpaceTransferError.itemUnavailable(.accessDenied) {
        check(true, "previous grant cannot override access denial")
    }
    let metrics = try transfer.executeDirectTransfer(
        grant: verifiedGrant, organizerPublicKeyB64: orgId.publicKeyB64,
        expectedSpaceId: spaceId, expectedAccessGeneration: doc.space.accessGeneration,
        expectedRequesterDeviceId: viewerId.deviceId, ownerBinding: binding,
        fileMetadata: fileItem.file!, destinationDirectory: dstDir, nowProvider: { nowMs + 26 }
    )
    check(metrics.verifiedSha256Hex.lowercased() == origSha, "executeDirectTransfer after verified grant matches SHA-256")

    // Zero document writes across disconnect/reconnect/prepare/verify/deny
    _ = tracker.markOwnerDisconnected(ownerDeviceId: ownerId.deviceId, connectionId: "conn-1")
    let docBytesAfter = try Data(contentsOf: docPath)
    check(docBytesBefore == docBytesAfter, "document bytes unchanged after disconnect/verify/grant flow")

    // 3. Same-size + SAME-MTIME content overwrite with known SHA-256 -> .versionChanged
    let (_, _, origDate) = try fileStatOnDisk(at: fileURL)
    var tampered = origBytes
    tampered[0] ^= 0xff
    try tampered.write(to: fileURL)
    try FileManager.default.setAttributes([.modificationDate: origDate], ofItemAtPath: fileURL.path)
    let tamperedStat = try fileStatOnDisk(at: fileURL)
    check(tamperedStat.size == binding.expectedSizeBytes && tamperedStat.modMs == binding.expectedModifiedAtMs, "tampered file kept exact same size and mtime")
    check(transfer.inspectLocalBinding(binding) == .versionChanged, "same-size + same-mtime overwrite detected via SHA-256")

    var transferBlocked = false
    do {
        _ = try transfer.executeDirectTransfer(
            grant: verifiedGrant, organizerPublicKeyB64: orgId.publicKeyB64,
            expectedSpaceId: spaceId, expectedAccessGeneration: doc.space.accessGeneration,
            expectedRequesterDeviceId: viewerId.deviceId, ownerBinding: binding,
            fileMetadata: fileItem.file!, destinationDirectory: dstDir, nowProvider: { nowMs + 27 }
        )
    } catch SharedSpaceTransferError.itemUnavailable(.versionChanged) {
        transferBlocked = true
    }
    check(transferBlocked, "executeDirectTransfer blocks same-size same-mtime tampered file")

    // 4. Limits without reference SHA-256 (explicitly documented):
    var noShaBinding = binding
    noShaBinding.verifiedSha256Hex = nil
    check(
        transfer.inspectLocalBinding(noShaBinding) == .available,
        "without reference SHA-256, same-size + same-mtime overwrite cannot be detected (documented limit)"
    )

    // Restore original bytes & mtime
    try origBytes.write(to: fileURL)
    try FileManager.default.setAttributes([.modificationDate: origDate], ofItemAtPath: fileURL.path)
    check(transfer.inspectLocalBinding(binding) == .available, "restored file returns .available")

    // 5. Metadata SHA-256 vs binding SHA-256 mismatch -> .versionChanged
    let mismatchDetail = SharedSpaceOriginalVerifier.inspectBinding(
        binding,
        expectedSpaceId: spaceId,
        expectedItemId: fileItem.itemId,
        expectedContentVersion: fileItem.file!.contentVersion,
        expectedSizeBytes: fileItem.file!.sizeBytes,
        metadataSha256Hex: String(repeating: "0", count: 64)
    )
    check(mismatchDetail.health == .versionChanged, "metadata vs binding SHA mismatch rejected as .versionChanged")

    // 6. Directory replacing file path -> .versionChanged
    let dirRepl = tempDir.appendingPathComponent("dir-instead-of-file", isDirectory: true)
    try FileManager.default.createDirectory(at: dirRepl, withIntermediateDirectories: true)
    var dirBinding = binding
    dirBinding.localPath = dirRepl.path
    dirBinding.expectedSizeBytes = try fileStatOnDisk(at: dirRepl).size
    dirBinding.expectedModifiedAtMs = try fileStatOnDisk(at: dirRepl).modMs
    check(transfer.inspectLocalBinding(dirBinding) == .versionChanged, "directory at file path rejected as .versionChanged")

    // 7. Volume mismatch -> .volumeDisconnected
    check(transfer.inspectLocalBinding(binding, currentVolumeId: "other-volume-uuid") == .volumeDisconnected, "mismatched volume returns .volumeDisconnected")

    // 8. Moved file -> .fileMoved (no automatic relink)
    let movedURL = srcDir.appendingPathComponent("alpha-moved.bin")
    try FileManager.default.moveItem(at: fileURL, to: movedURL)
    check(transfer.inspectLocalBinding(binding) == .fileMoved, "moved file returns .fileMoved without auto-relink")
    check(try store.loadLocalBindings(spaceId: spaceId).first(where: { $0.itemId == binding.itemId })?.localPath == binding.localPath, "binding path not mutated automatically")

    // 9. Controlled source regression tests:
    // 9a. SHA-256 read error MUST fail closed (.accessDenied), NEVER .available!
    let baseStat = SpaceFileStat(isRegularFile: true, sizeBytes: 128, modifiedAtMs: 1_000, identity: SpaceFileIdentity(deviceId: 1, inode: 99))
    let synthBinding = SpaceLocalFileBinding(
        itemId: fileItem.itemId, spaceId: spaceId, localPath: "/virtual/a.bin",
        volumeIdentifier: "vol-v", volumeName: "Virtual",
        expectedSizeBytes: 128, expectedModifiedAtMs: 1_000,
        verifiedContentVersion: fileItem.file!.contentVersion,
        verifiedSha256Hex: sha256Hex(Data(repeating: 1, count: 128)),
        bookmarkB64: nil, readable: true, lastCheckedAtMs: 1_000
    )
    let failReadSrc = ControlledFileSource(
        data: Data(repeating: 1, count: 128),
        pathStats: [baseStat],
        failOnRead: .ioError("EIO")
    )
    check(
        transfer.inspectLocalBinding(synthBinding, currentVolumeId: "vol-v", fileSource: failReadSrc) == .accessDenied,
        "REGRESSION: inspectLocalBinding fails closed on SHA-256 read error"
    )
    let failVerifyOut = transfer.verifyAndReportLocalOriginal(
        spaceId: spaceId, item: fileItem, localDeviceId: ownerId.deviceId,
        binding: SpaceLocalFileBinding(
            itemId: fileItem.itemId, spaceId: spaceId, localPath: "/virtual/a.bin",
            volumeIdentifier: "vol-v", volumeName: "Virtual",
            expectedSizeBytes: fileItem.file!.sizeBytes, expectedModifiedAtMs: 1_000,
            verifiedContentVersion: fileItem.file!.contentVersion,
            verifiedSha256Hex: sha256Hex(Data(repeating: 1, count: Int(fileItem.file!.sizeBytes))),
            bookmarkB64: nil, readable: true, lastCheckedAtMs: 1_000
        ),
        connectionId: "conn-1", accessGeneration: doc.space.accessGeneration,
        checkSequence: 1, currentVolumeId: "vol-v", nowMs: nowMs,
        fileSource: ControlledFileSource(
            data: Data(repeating: 1, count: Int(fileItem.file!.sizeBytes)),
            pathStats: [SpaceFileStat(isRegularFile: true, sizeBytes: fileItem.file!.sizeBytes, modifiedAtMs: 1_000, identity: SpaceFileIdentity(deviceId: 1, inode: 99))],
            failOnRead: .ioError("EIO")
        )
    )
    if case let .checked(rep, det) = failVerifyOut {
        check(rep.health == .accessDenied && det.health == .accessDenied, "REGRESSION: verifyAndReportLocalOriginal fails closed on SHA-256 read error")
    } else {
        check(false, "expected checked outcome on read error")
    }

    // 9b. Modification during check (mtime / inode changed between stat1 and stat2)
    let statAfter = SpaceFileStat(isRegularFile: true, sizeBytes: 128, modifiedAtMs: 2_000, identity: SpaceFileIdentity(deviceId: 1, inode: 99))
    let raceSrc = ControlledFileSource(data: Data(repeating: 1, count: 128), pathStats: [baseStat, statAfter], handleStats: [baseStat, baseStat])
    let raceDetail = SharedSpaceOriginalVerifier.inspectBinding(synthBinding, currentVolumeId: "vol-v", fileSource: raceSrc)
    check(raceDetail.health == .versionChanged && raceDetail.modifiedDuringCheck, "mid-check modification detected")

    // 9c. Host without original must NOT inspect foreign path
    let spySrc = ControlledFileSource(data: Data(), pathStats: [baseStat])
    let foreignOut = transfer.verifyAndReportLocalOriginal(
        spaceId: spaceId, item: fileItem, localDeviceId: orgId.deviceId,
        binding: binding, connectionId: "conn-org", accessGeneration: doc.space.accessGeneration,
        checkSequence: 1, nowMs: nowMs, fileSource: spySrc
    )
    check(foreignOut == .foreignOwnerNotInspected && spySrc.totalCalls == 0, "foreign host does zero filesystem calls")

    // 9d. Streaming check on 1 MiB file never requests chunk > 256 KiB
    let oneMiB = Data((0..<(1024 * 1024)).map { UInt8($0 & 0xff) })
    let oneMiBStat = SpaceFileStat(isRegularFile: true, sizeBytes: UInt64(oneMiB.count), modifiedAtMs: 5_000, identity: SpaceFileIdentity(deviceId: 1, inode: 77))
    let oneMiBBinding = SpaceLocalFileBinding(
        itemId: fileItem.itemId, spaceId: spaceId, localPath: "/virtual/1m.bin",
        volumeIdentifier: "vol-v", volumeName: "Virtual",
        expectedSizeBytes: UInt64(oneMiB.count), expectedModifiedAtMs: 5_000,
        verifiedContentVersion: fileItem.file!.contentVersion,
        verifiedSha256Hex: sha256Hex(oneMiB),
        bookmarkB64: nil, readable: true, lastCheckedAtMs: 5_000
    )
    let streamSrc = ControlledFileSource(data: oneMiB, pathStats: [oneMiBStat])
    let streamDet = SharedSpaceOriginalVerifier.inspectBinding(oneMiBBinding, currentVolumeId: "vol-v", fileSource: streamSrc)
    check(
        streamDet.health == .available && streamSrc.maxChunkRequested > 0 && streamSrc.maxChunkRequested <= SharedSpaceOriginalVerifier.hashChunkSize,
        "streaming SHA-256 chunks <= 256 KiB (max=\(streamSrc.maxChunkRequested))"
    )

    // 9e. Async verification runs off the main thread
    let sem = DispatchSemaphore(value: 0)
    final class AsyncFlag: @unchecked Sendable {
        var value = false
    }
    let asyncOk = AsyncFlag()
    Task.detached {
        let out = await transfer.verifyAndReportLocalOriginalAsync(
            spaceId: spaceId, item: fileItem, localDeviceId: ownerId.deviceId,
            binding: SpaceLocalFileBinding(
                itemId: fileItem.itemId, spaceId: spaceId, localPath: "/virtual/async.bin",
                volumeIdentifier: "vol-v", volumeName: "Virtual",
                expectedSizeBytes: fileItem.file!.sizeBytes, expectedModifiedAtMs: 1_000,
                verifiedContentVersion: fileItem.file!.contentVersion,
                verifiedSha256Hex: sha256Hex(Data(repeating: 2, count: Int(fileItem.file!.sizeBytes))),
                bookmarkB64: nil, readable: true, lastCheckedAtMs: 1_000
            ),
            connectionId: "conn-1", accessGeneration: doc.space.accessGeneration,
            checkSequence: 2, currentVolumeId: "vol-v", nowMs: nowMs,
            fileSource: ControlledFileSource(
                data: Data(repeating: 2, count: Int(fileItem.file!.sizeBytes)),
                pathStats: [SpaceFileStat(isRegularFile: true, sizeBytes: fileItem.file!.sizeBytes, modifiedAtMs: 1_000, identity: SpaceFileIdentity(deviceId: 1, inode: 101))]
            )
        )
        if case let .checked(rep, det) = out {
            asyncOk.value = (rep.health == .available && det.health == .available)
        }
        sem.signal()
    }
    sem.wait()
    check(asyncOk.value, "async owner verification completes cleanly")
    print("OK: disk, engine, regression, streaming, and async tests")
}

private func runBenchmark10000(tempDir: URL) throws {
    let storeDir = tempDir.appendingPathComponent("bench-store", isDirectory: true)
    let store = try SharedSpaceStore(directoryURL: storeDir)
    let nowMs: Int64 = 1_700_000_000_000

    let space = SharedSpace(
        spaceId: "sp-bench-10k",
        title: "Bench 10k",
        organizerDeviceId: "dev-org",
        mode: .folder,
        preferredView: .list,
        state: .active,
        manualApproval: false,
        createdAtMs: nowMs,
        expiresAtMs: nil,
        catalogRevision: 1,
        accessGeneration: 1,
        lastSyncedAtMs: nowMs
    )
    let members = [
        SpaceDeviceMember(deviceId: "dev-org", publicKeyB64: "org", displayName: "Org", deviceLabel: nil, role: .organizer, status: .approved, isTemporaryGuest: false, joinedAtMs: nowMs, lastSeenAtMs: nowMs, accessGeneration: 1),
        SpaceDeviceMember(deviceId: "dev-a", publicKeyB64: "a", displayName: "Owner A", deviceLabel: nil, role: .member, status: .approved, isTemporaryGuest: false, joinedAtMs: nowMs, lastSeenAtMs: nowMs, accessGeneration: 1),
        SpaceDeviceMember(deviceId: "dev-b", publicKeyB64: "b", displayName: "Owner B", deviceLabel: nil, role: .member, status: .approved, isTemporaryGuest: false, joinedAtMs: nowMs, lastSeenAtMs: nowMs, accessGeneration: 1),
        SpaceDeviceMember(deviceId: "dev-v", publicKeyB64: "v", displayName: "Viewer", deviceLabel: nil, role: .viewer, status: .approved, isTemporaryGuest: false, joinedAtMs: nowMs, lastSeenAtMs: nowMs, accessGeneration: 1),
    ]
    let baseItem = SpaceItem(
        itemId: "base", spaceId: space.spaceId, kind: .file, authorDeviceId: "dev-a",
        parentFolderId: nil, title: "base", noteText: nil, linkURL: nil,
        file: SpaceFileMetadata(
            sourceDeviceId: "dev-a", displayName: "base.bin", relativePath: "base.bin",
            sizeBytes: 1024, mimeType: "application/octet-stream", contentVersion: "v1",
            sha256Hex: nil, availability: .available, thumbnailRef: nil, thumbnailWidth: nil,
            thumbnailHeight: nil, thumbnailBytes: nil
        ),
        boardPosition: nil, zoneId: nil, revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
    )
    var items: [SpaceItem] = []
    items.reserveCapacity(10_000)
    for i in 0..<5_000 {
        items.append(makeItem(base: baseItem, id: "a-\(i)", kind: .file, ownerId: "dev-a", contentVersion: "v1"))
    }
    for i in 0..<3_000 {
        items.append(makeItem(base: baseItem, id: "b-\(i)", kind: .file, ownerId: "dev-b", contentVersion: "v1"))
    }
    for i in 0..<2_000 {
        items.append(makeItem(base: baseItem, id: "n-\(i)", kind: i % 2 == 0 ? .note : .link, ownerId: "dev-a", contentVersion: nil))
    }

    try store.saveSpaceDocument(SharedSpaceDocument(space: space, members: members, items: items, opLog: [], invites: []))
    let docPath = storeDir.appendingPathComponent("spaces/\(space.spaceId).json")
    let docBefore = try Data(contentsOf: docPath)

    // Single document load
    var docLoads = 0
    let tLoad = DispatchTime.now().uptimeNanoseconds
    let loaded = try store.loadSpaceDocument(spaceId: space.spaceId)!
    docLoads += 1
    let index = SpaceFileCatalogIndex(document: loaded, spaceClosed: false)
    let indexMs = Double(DispatchTime.now().uptimeNanoseconds - tLoad) / 1_000_000.0

    let tracker = SharedSpaceFileAvailabilityTracker(organizerOnline: true)
    _ = tracker.markOwnerConnected(ownerDeviceId: "dev-a", connectionId: "conn-a1", accessGeneration: 1, nowMs: nowMs)
    _ = tracker.markOwnerConnected(ownerDeviceId: "dev-b", connectionId: "conn-b1", accessGeneration: 1, nowMs: nowMs)
    for i in 0..<5_000 {
        let rep = SpaceFileVerificationReport(
            spaceId: space.spaceId, itemId: "a-\(i)", ownerDeviceId: "dev-a", contentVersion: "v1",
            connectionId: "conn-a1", accessGeneration: 1, checkSequence: 1, health: .available,
            checkedAtMs: nowMs, bindingFingerprint: nil
        )
        _ = tracker.recordVerificationResult(rep, authenticatedSenderDeviceId: "dev-a", in: index, nowMs: nowMs)
    }
    for i in 0..<3_000 {
        let rep = SpaceFileVerificationReport(
            spaceId: space.spaceId, itemId: "b-\(i)", ownerDeviceId: "dev-b", contentVersion: "v1",
            connectionId: "conn-b1", accessGeneration: 1, checkSequence: 1, health: .available,
            checkedAtMs: nowMs, bindingFingerprint: nil
        )
        _ = tracker.recordVerificationResult(rep, authenticatedSenderDeviceId: "dev-b", in: index, nowMs: nowMs)
    }

    // Disconnect Owner A
    let tDisc = DispatchTime.now().uptimeNanoseconds
    _ = tracker.markOwnerDisconnected(ownerDeviceId: "dev-a", connectionId: "conn-a1")
    let discOpMs = Double(DispatchTime.now().uptimeNanoseconds - tDisc) / 1_000_000.0
    let afterDisc = tracker.evaluateAllFiles(in: index, requesterDeviceId: "dev-v", nowMs: nowMs)
    let discEvalMs = Double(DispatchTime.now().uptimeNanoseconds - tDisc) / 1_000_000.0
    let discAOffline = afterDisc.filter { $0.key.hasPrefix("a-") && $0.value.effectiveAvailability == .ownerOffline && !$0.value.canRequestDownload }.count
    let discBAvail = afterDisc.filter { $0.key.hasPrefix("b-") && $0.value.effectiveAvailability == .available && $0.value.canRequestDownload }.count

    // Reconnect Owner A (pending)
    let tReconn = DispatchTime.now().uptimeNanoseconds
    _ = tracker.markOwnerConnected(ownerDeviceId: "dev-a", connectionId: "conn-a2", accessGeneration: 1, nowMs: nowMs + 10)
    let afterReconn = tracker.evaluateAllFiles(in: index, requesterDeviceId: "dev-v", nowMs: nowMs + 10)
    let reconnEvalMs = Double(DispatchTime.now().uptimeNanoseconds - tReconn) / 1_000_000.0
    let reconnAPending = afterReconn.filter { $0.key.hasPrefix("a-") && $0.value.verificationState == .pending && !$0.value.canRequestDownload }.count

    // Recover Owner A (5,000 reports)
    let tRecov = DispatchTime.now().uptimeNanoseconds
    for i in 0..<5_000 {
        let rep = SpaceFileVerificationReport(
            spaceId: space.spaceId, itemId: "a-\(i)", ownerDeviceId: "dev-a", contentVersion: "v1",
            connectionId: "conn-a2", accessGeneration: 1, checkSequence: 1, health: .available,
            checkedAtMs: nowMs + 20, bindingFingerprint: nil
        )
        _ = tracker.recordVerificationResult(rep, authenticatedSenderDeviceId: "dev-a", in: index, nowMs: nowMs + 20)
    }
    let afterRecov = tracker.evaluateAllFiles(in: index, requesterDeviceId: "dev-v", nowMs: nowMs + 20)
    let recovTotalMs = Double(DispatchTime.now().uptimeNanoseconds - tRecov) / 1_000_000.0
    let recovAAvail = afterRecov.filter { $0.key.hasPrefix("a-") && $0.value.effectiveAvailability == .available && $0.value.canRequestDownload }.count

    let docAfter = try Data(contentsOf: docPath)
    check(docLoads == 1 && docBefore == docAfter, "10k benchmark used 1 doc load and 0 writes")
    check(discAOffline == 5_000 && discBAvail == 3_000 && index.nonFileItemCount == 2_000, "10k disconnect counts exact")
    check(reconnAPending == 5_000, "10k reconnect pending counts exact")
    check(recovAAvail == 5_000, "10k recovery counts exact")

    print(String(format: "BENCH-SWIFT 10000 cards: docLoads=%d docWrites=0 load+index=%.2fms disconnectOp=%.2fms disconnect+eval=%.2fms reconnectPending+eval=%.2fms recovery(5000)+eval=%.2fms",
                 docLoads, indexMs, discOpMs, discEvalMs, reconnEvalMs, recovTotalMs))
}

@main
enum VerifySpaceFileAvailabilityMain {
    static func main() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-s41-swift-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            try runFixtureVectors()
            try runDiskAndEngineTests(tempDir: tempDir)
            try runBenchmark10000(tempDir: tempDir)
        } catch {
            checkState.recordFailure("uncaught error: \(error)")
        }

        let counts = checkState.counts
        print("VerifySpaceFileAvailability: \(counts.passed) passed, \(counts.failed) failed")
        if counts.failed > 0 {
            exit(1)
        }
    }
}
