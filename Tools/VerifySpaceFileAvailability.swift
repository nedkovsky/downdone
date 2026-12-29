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

// MARK: - S4.2a Wire Vectors, Controlled Host/Guest Scenarios & 10k Live Status Benchmark

private final class MockFileStatusTransport: SpaceCursorTransport, @unchecked Sendable {
    let events: AsyncStream<P2PTransportEvent>
    private let cont: AsyncStream<P2PTransportEvent>.Continuation
    let cursorMessages: AsyncStream<Data>
    private let cursorCont: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var openFlag = true
    private var sentFrames: [Data] = []
    private var cursorFrames: [Data] = []
    private var bufferedBytes = 0
    private var maxMsgBytes: Int
    private var lowThreshold = 0
    private var onSend: (@Sendable (Data) -> Void)?
    private var failNextSend = false

    init(maxMessageSize: Int = 65_536) {
        self.maxMsgBytes = maxMessageSize
        var c: AsyncStream<P2PTransportEvent>.Continuation!
        self.events = AsyncStream { c = $0 }
        self.cont = c
        var cc: AsyncStream<Data>.Continuation!
        self.cursorMessages = AsyncStream { cc = $0 }
        self.cursorCont = cc
    }

    var isOpen: Bool { lock.withLock { openFlag } }
    var bufferedAmount: Int { lock.withLock { bufferedBytes } }
    var negotiatedMaxMessageSize: Int { lock.withLock { maxMsgBytes } }
    var cursorOpen: Bool { isOpen }
    var localSDP: String? { nil }
    var remoteSDP: String? { nil }
    var selectedRoute: P2PTransportRoute? { nil }

    func setOnSend(_ handler: (@Sendable (Data) -> Void)?) { lock.withLock { onSend = handler } }
    func setBufferedAmount(_ bytes: Int) { lock.withLock { bufferedBytes = bytes } }
    func setFailNextSend(_ flag: Bool) { lock.withLock { failNextSend = flag } }
    func setMaxMessageSize(_ bytes: Int) { lock.withLock { maxMsgBytes = bytes } }
    func drainBuffer() {
        lock.withLock { bufferedBytes = 0 }
        cont.yield(.bufferedAmountLow)
    }
    func injectIncoming(_ data: Data) { cont.yield(.dataChannelMessage(data)) }
    func injectCursor(_ data: Data) { cursorCont.yield(data) }
    func popSent() -> [Data] { lock.withLock { let copy = sentFrames; sentFrames.removeAll(); return copy } }
    func allSent() -> [Data] { lock.withLock { sentFrames } }
    func allCursors() -> [Data] { lock.withLock { cursorFrames } }

    func startOffer(channelLabel: String) throws {}
    func setRemoteDescription(sdp: String, type: String) throws {}
    func addRemoteCandidate(candidate: String, sdpMid: String?) throws {}
    func enableCursorChannel(initiator: Bool) throws {}
    func sendCursor(_ data: Data) -> Bool {
        guard isOpen else { return false }
        lock.withLock { cursorFrames.append(data) }
        return true
    }
    func setBufferedAmountLowThreshold(_ bytes: Int) { lock.withLock { lowThreshold = bytes } }
    func waitForDrain(timeoutSeconds: TimeInterval) async {}
    func send(_ data: Data) throws {
        let cb: (@Sendable (Data) -> Void)?
        let shouldFail: Bool
        lock.lock()
        shouldFail = !openFlag || failNextSend
        if failNextSend { failNextSend = false }
        if !shouldFail {
            sentFrames.append(data)
        }
        cb = onSend
        lock.unlock()
        if shouldFail { throw SpaceFileSourceError.ioError("send_failed") }
        cb?(data)
    }
    func close() {
        lock.withLock { openFlag = false }
        cont.yield(.dataChannelClosed)
        cont.finish()
        cursorCont.finish()
    }
}

private final class GateFileSource: SpaceLocalFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var inspectedPaths: [String] = []
    private var blocked = false
    private let gate = DispatchSemaphore(value: 0)
    private var contentByPath: [String: Data] = [:]
    private var mtimeByPath: [String: Int64] = [:]

    func setFile(path: String, data: Data, mtimeMs: Int64) {
        lock.withLock {
            contentByPath[path] = data
            mtimeByPath[path] = mtimeMs
        }
    }
    func setBlocked(_ flag: Bool) { lock.withLock { blocked = flag } }
    func releaseAll(count: Int = 16) { for _ in 0..<count { gate.signal() } }
    func inspectedCount() -> Int { lock.withLock { inspectedPaths.count } }
    func inspectedPathList() -> [String] { lock.withLock { inspectedPaths } }

    func volumeMountExists(forLocalPath path: String) -> Bool { true }
    func stat(path: String) throws -> SpaceFileStat {
        let shouldBlock: Bool
        let data: Data?
        let mtime: Int64
        lock.lock()
        inspectedPaths.append(path)
        shouldBlock = blocked
        data = contentByPath[path]
        mtime = mtimeByPath[path] ?? 1000
        lock.unlock()
        if shouldBlock { gate.wait() }
        guard let data else { throw SpaceFileSourceError.notFound }
        return SpaceFileStat(isRegularFile: true, sizeBytes: UInt64(data.count), modifiedAtMs: mtime,
                             identity: SpaceFileIdentity(deviceId: 1, inode: UInt64(abs(path.hashValue))))
    }
    func openForReading(path: String) throws -> any SpaceFileReadStream {
        let (data, mtime) = lock.withLock { (contentByPath[path], mtimeByPath[path] ?? 1000) }
        guard let data else { throw SpaceFileSourceError.notFound }
        return MemStream(data: data, mtimeMs: mtime, inode: UInt64(abs(path.hashValue)))
    }
    private final class MemStream: SpaceFileReadStream {
        private let data: Data
        private let mtimeMs: Int64
        private let inode: UInt64
        private var offset = 0
        init(data: Data, mtimeMs: Int64, inode: UInt64) {
            self.data = data; self.mtimeMs = mtimeMs; self.inode = inode
        }
        func statHandle() throws -> SpaceFileStat {
            SpaceFileStat(isRegularFile: true, sizeBytes: UInt64(data.count), modifiedAtMs: mtimeMs,
                          identity: SpaceFileIdentity(deviceId: 1, inode: inode))
        }
        func readChunk(maxBytes: Int) throws -> Data {
            guard offset < data.count else { return Data() }
            let end = min(data.count, offset + maxBytes)
            let slice = data[offset..<end]
            offset = end
            return Data(slice)
        }
        func close() {}
    }
}

private func jsonObj(_ dict: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: dict)
}

private func runTransferControlVectors() throws {
    let signer = SharedSpaceDeviceIdentity(deviceId: "organizer")
    let peer = SharedSpaceDeviceIdentity(deviceId: "owner")
    let grant = try signer.signTransferGrant(SpaceTransferGrant(
        grantId: "g-1", spaceId: "space", accessGeneration: .max,
        organizerDeviceId: signer.deviceId, requesterDeviceId: "requester", ownerDeviceId: peer.deviceId,
        itemId: "file-1", contentVersion: "v1:100", transferId: "xfer-1",
        issuedAtMs: .max - 120_000, expiresAtMs: .max, signatureB64: ""
    ))
    let message = SpaceTransferControl.grant(grant: grant, peerPublicKeyB64: peer.publicKeyB64)
    let frames: [SpaceTransferControl] = [
        .subscribe, .request(transferId: "xfer-1", itemId: "file-1", contentVersion: "v1:100"),
        message, .cancel(transferId: "xfer-1"), .ended(transferId: "xfer-1", reason: "revoked")
    ]
    for frame in frames {
        let encoded = try frame.encode()
        let decoded = try SpaceTransferControl.decode(encoded)
        check(decoded == frame, "transfer control round-trip including UInt64 and Int64 boundaries")
        var fields = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        fields["local_path"] = "private"
        check((try? SpaceTransferControl.decode(jsonObj(fields))) == nil, "reject extra control field")
    }
    let original = try JSONSerialization.jsonObject(with: message.encode()) as! [String: Any]
    let nested = original["grant"] as! [String: Any]
    check(nested["access_generation"] as? String == String(UInt64.max)
          && nested["expires_at_ms"] as? String == String(Int64.max), "grant wire integers are strings")
    let malformed: [(String, Any)] = [
        ("access_generation", 1), ("access_generation", "01"), ("access_generation", "18446744073709551616"),
        ("issued_at_ms", "-1"), ("issued_at_ms", "0"), ("expires_at_ms", String(UInt64.max)),
        ("signature_b64", "not-a-signature"), ("binding_fingerprint", "private"),
        ("requester_device_id", peer.deviceId), ("content_version", "../secret")
    ]
    for (name, value) in malformed {
        var fields = original, badGrant = nested
        badGrant[name] = value
        fields["grant"] = badGrant
        check((try? SpaceTransferControl.decode(jsonObj(fields))) == nil, "reject invalid grant field " + name)
    }
    var fields = original
    fields["peer_public_key_b64"] = grant.signatureB64
    check((try? SpaceTransferControl.decode(jsonObj(fields))) == nil, "reject malformed peer key")
    let subscribe = try SpaceTransferControl.subscribe.encode()
    let exact = subscribe + Data(repeating: 32, count: 8192 - subscribe.count)
    check((try? SpaceTransferControl.decode(exact)) == .subscribe
          && (try? SpaceTransferControl.decode(exact + Data([32]))) == nil, "8192-byte transfer control budget")
    for text in [
        #"{"type":"SPACE_TRANSFER_SUBSCRIBE","transfer_control_version":true}"#,
        #"{"type":"SPACE_TRANSFER_SUBSCRIBE","transfer_control_version":1,"transfer_control_version":1}"#,
        #"{"type":"SPACE_TRANSFER_UNKNOWN","transfer_control_version":1}"#
    ] {
        check((try? SpaceTransferControl.decode(Data(text.utf8))) == nil, "reject invalid transfer control")
    }
    check((try? SpaceTransferControl.ended(transferId: "xfer-1", reason: "custom").encode()) == nil
          && (try? SpaceTransferControl.cancel(transferId: "/tmp/path").encode()) == nil,
          "outbound control rejects free-form reasons and paths")
}

private func runFileStatusVectors() throws {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("fixtures/stage7/space-file-status-vectors.json")
    let raw = try Data(contentsOf: url)
    let root = try JSONSerialization.jsonObject(with: raw) as! [String: Any]

    // 1. Capability negotiation vectors (including mixed pages & bool/string rejection).
    let capCases = root["snapshot_capabilities"] as! [[String: Any]]
    for c in capCases {
        let label = c["label"] as! String
        let pages = c["pages"] as! [[String: Any]]
        let expected = c["supportsFileStatus"] as! Bool
        var reader = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: "sp-cap")
        var finalSnap: SharedSpaceGuestSession.Snapshot?
        for (idx, p) in pages.enumerated() {
            var frame: [String: Any] = [
                "type": "SPACE_CATALOG_SNAPSHOT",
                "space": ["title": "Caps", "preferred_view": "board"],
                "revision": "10",
                "offset": idx,
                "next": idx + 1 < pages.count ? (idx + 1) : NSNull(),
            ]
            if let cv = p["catalog_version"], !(cv is NSNull) {
                frame["catalog_version"] = cv
                frame["space_id"] = "sp-cap"
                frame["access_generation"] = "9007199254740993"
                frame["zones"] = []
                frame["items"] = [[
                    "item_id": "n-\(idx)", "kind": "note", "author_device_id": "dev-a",
                    "title": "N\(idx)", "note_text": "ok",
                    "item_revision": "1", "access_generation": "9007199254740993",
                ]]
            } else {
                frame["items"] = [[
                    "item_id": "n-\(idx)", "kind": "note", "author_device_id": "dev-a",
                    "title": "N\(idx)", "note_text": "ok",
                ]]
            }
            if let fsv = p["file_status_version"] {
                frame["file_status_version"] = fsv
            }
            let res = try reader.append(jsonObj(frame))
            if case .complete(let snap) = res { finalSnap = snap }
        }
        check(finalSnap?.supportsFileStatus == expected, "file status cap vector: \(label)")
    }

    // Offset-0 restart resets file_status_version cleanly.
    do {
        var reader = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: "sp-cap")
        let p0 = jsonObj([
            "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "file_status_version": 1,
            "space_id": "sp-cap", "access_generation": "1", "revision": "10",
            "space": ["title": "Caps", "preferred_view": "board"],
            "offset": 0, "next": 1, "zones": [],
            "items": [["item_id": "n-0", "kind": "note", "author_device_id": "d", "title": "A", "item_revision": "1", "access_generation": "1"]],
        ])
        let p0Restart = jsonObj([
            "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2,
            "space_id": "sp-cap", "access_generation": "1", "revision": "11",
            "space": ["title": "Caps", "preferred_view": "board"],
            "offset": 0, "next": NSNull(), "zones": [],
            "items": [["item_id": "n-0", "kind": "note", "author_device_id": "d", "title": "A", "item_revision": "1", "access_generation": "1"]],
        ])
        _ = try reader.append(p0)
        if case .complete(let snap) = try reader.append(p0Restart) {
            check(!snap.supportsFileStatus, "CatalogReader restart at offset 0 resets file_status_version")
        } else {
            check(false, "CatalogReader restart at offset 0 should complete")
        }
    }

    // 2. Wire frame codec vectors.
    func runFrameVectors<T>(_ key: String, decode: (Data) -> T?) {
        let cases = root[key] as! [[String: Any]]
        for c in cases {
            let label = c["label"] as! String
            let valid = c["valid"] as! Bool
            let frameData = jsonObj(c["frame"] as! [String: Any])
            let decoded = decode(frameData)
            check((decoded != nil) == valid, "\(key): \(label)")
        }
    }
    runFrameVectors("subscribe_frames") { SpaceFileStatus.SubscribeFrame.decode($0) }
    runFrameVectors("session_frames") { SpaceFileStatus.SessionFrame.decode($0) }
    runFrameVectors("report_frames") { SpaceFileStatus.ReportFrame.decode($0) }
    runFrameVectors("invalidate_frames") { SpaceFileStatus.InvalidateFrame.decode($0) }
    runFrameVectors("status_snapshot_frames") { SpaceFileStatus.SnapshotFrame.decode($0) }
    runFrameVectors("status_delta_frames") { SpaceFileStatus.DeltaFrame.decode($0) }

    // 3. ClientStore apply sequences.
    let seqCases = root["client_apply_sequences"] as! [[String: Any]]
    for seq in seqCases {
        let sid = seq["space_id"] as! String
        let gen = UInt64(seq["access_generation"] as! String)!
        let id = seq["id"] as! String
        var store = SpaceFileStatus.ClientStore(expectedSpaceId: sid)
        _ = store.beginGeneration(gen, catalogFileVersions: ["f1": "v1", "f2": "v1"])
        var allOk = true
        for step in seq["steps"] as! [[String: Any]] {
            let op = step["op"] as! String
            switch op {
            case "snapshot_page":
                let eff = SpaceFileAvailability(rawValue: step["availability"] as! String)!
                let vs = SpaceFileVerificationState(rawValue: step["verification_state"] as! String)!
                let reason = SpaceFileAvailabilityReason(rawValue: step["reason"] as! String)!
                let fh = (step["failed_health"] as? String).flatMap { SharedSpaceBindingHealth(rawValue: $0) }
                let entry = SpaceFileStatus.PublicEntry(
                    itemId: step["item_id"] as! String, contentVersion: "v1",
                    effectiveAvailability: eff, verificationState: vs, reason: reason, failedHealth: fh
                )
                let frame = SpaceFileStatus.SnapshotFrame(
                    spaceId: sid, accessGeneration: gen,
                    snapshotId: UInt64(step["snapshot_id"] as! String)!,
                    statusSeq: UInt64(step["status_seq"] as! String)!,
                    pageIndex: step["page_index"] as! Int,
                    totalPages: step["total_pages"] as! Int,
                    entries: [entry]
                )
                let res = store.applySnapshotPage(frame)
                let exp = step["expected"] as! String
                let tag: String
                switch res {
                case .ignored: tag = "ignored"
                case .incomplete: tag = "incomplete"
                case .completed: tag = "completed"
                case .needsResync: tag = "needs_resync"
                }
                if tag != exp { allOk = false }
            case "delta":
                let eff = SpaceFileAvailability(rawValue: step["availability"] as! String)!
                let vs = SpaceFileVerificationState(rawValue: step["verification_state"] as! String)!
                let reason = SpaceFileAvailabilityReason(rawValue: step["reason"] as! String)!
                let entry = SpaceFileStatus.PublicEntry(
                    itemId: step["item_id"] as! String, contentVersion: "v1",
                    effectiveAvailability: eff, verificationState: vs, reason: reason, failedHealth: nil
                )
                let frame = SpaceFileStatus.DeltaFrame(
                    spaceId: sid, accessGeneration: gen,
                    baseStatusSeq: UInt64(step["base_status_seq"] as! String)!,
                    statusSeq: UInt64(step["status_seq"] as! String)!,
                    entries: [entry], removedItemIds: []
                )
                let res = store.applyDelta(frame)
                let exp = step["expected"] as! String
                let tag: String
                switch res {
                case .ignored: tag = "ignored"
                case .incomplete: tag = "incomplete"
                case .completed: tag = "completed"
                case .needsResync: tag = "needs_resync"
                }
                if tag != exp { allOk = false }
            case "assert_status":
                let itemId = step["item_id"] as! String
                let expAvail = SpaceFileAvailability(rawValue: step["expected_availability"] as! String)!
                let expState = SpaceFileVerificationState(rawValue: step["expected_state"] as! String)!
                guard let actual = store.status(for: itemId),
                      actual.effectiveAvailability == expAvail,
                      actual.verificationState == expState,
                      actual.canStartTransfer == false else {
                    allOk = false
                    break
                }
            default:
                allOk = false
            }
        }
        check(allOk, "client_apply_sequence: \(id)")
    }

    let invalidations = (0..<257).map {
        SpaceFileStatus.InvalidateItem(itemId: "file-\($0)-" + String(repeating: "a", count: 48),
                                       minCheckSequence: UInt64.max)
    }
    for budget in [512, 8192] {
        let batches = SpaceFileStatus.packInvalidations(spaceId: "space", accessGeneration: 2,
            checkSessionId: "fchk-1", items: invalidations, maxBytes: budget) ?? []
        check(batches.allSatisfy { $0.count <= budget } && batches.flatMap {
            SpaceFileStatus.InvalidateFrame.decode($0, maxBytes: budget)?.items ?? []
        } == invalidations, "all invalidations delivered within budget \(budget)")
    }
    var guarded = SpaceFileStatus.ClientStore(expectedSpaceId: "space")
    _ = guarded.beginGeneration(2, catalogFileVersions: ["f": "v2"])
    _ = guarded.beginGeneration(1, catalogFileVersions: ["f": "v1"])
    func page(_ id: UInt64, _ seq: UInt64) -> SpaceFileStatus.SnapshotFrame {
        .init(spaceId: "space", accessGeneration: 2, snapshotId: id, statusSeq: seq,
              pageIndex: 0, totalPages: 1, entries: [
                .init(itemId: "f", contentVersion: "v2", effectiveAvailability: .available,
                      verificationState: .verified, reason: .available, failedHealth: nil)
              ])
    }
    _ = guarded.applySnapshotPage(page(1, 8))
    check(guarded.status(for: "f")?.reason == .available, "older generation cannot pin obsolete version")
    guarded.discardForResync()
    _ = guarded.applySnapshotPage(page(2, 7))
    check(guarded.allStatuses().isEmpty, "older snapshot cannot restore availability after a gap")
    _ = guarded.applySnapshotPage(page(3, 9))
    check(guarded.status(for: "f")?.reason == .available, "fresh snapshot recovers after gap")

    // 4. Capability preservation across zone_delta and exact zero-leak check on encoded frames.
    let prevSnap = SharedSpaceGuestSession.Snapshot(
        revision: 1, title: "S", preferredView: .board, pageCount: 1,
        items: [
            try JSONDecoder().decode(SharedSpaceGuestSession.CatalogItem.self, from: jsonObj([
                "itemId": "c1", "authorDeviceId": "a", "title": "C1", "kind": "note",
                "itemRevision": "1", "accessGeneration": "1", "zoneId": "z1",
                "boardX": 10, "boardY": 10, "boardWidth": 100, "boardHeight": 80, "boardZIndex": 1,
            ]))
        ],
        zones: [
            try JSONDecoder().decode(SharedSpaceGuestSession.CatalogZone.self, from: jsonObj([
                "zoneId": "z1", "title": "Z1", "revision": "1",
                "boardX": 0, "boardY": 0, "boardWidth": 200, "boardHeight": 200, "boardZIndex": 0,
            ]))
        ],
        accessGeneration: 1,
        supportsZoneCommands: true, supportsCursors: true, supportsDrag: true,
        supportsZoneDrag: true, supportsFileStatus: true
    )
    let deltaSnap = SharedSpaceGuestSession.applyZoneDelta(
        SharedSpaceGuestSession.ZoneDelta(
            version: 1, kind: "move_zone", accessGeneration: "1",
            zoneId: "z1", baseZoneRevision: "1", zoneRevision: "2",
            boardX: 50, boardY: 60,
            items: [SharedSpaceGuestSession.ZoneDeltaItem(itemId: "c1", boardX: 60, boardY: 70)]
        ),
        base: "1", revision: 2, to: prevSnap
    )
    check(deltaSnap?.supportsFileStatus == true, "zone_delta preserves supportsFileStatus")
}

private let forbiddenPublicKeys: Set<String> = [
    "local_path", "volume_identifier", "volume_name", "bookmark_b64",
    "binding_fingerprint", "owner_device_id", "role", "display_name",
    "check_session_id", "check_sequence", "checked_at_ms", "can_request_download",
    "secrets", "pin",
]

private func assertNoPrivateLeak(in frames: [Data], label: String) {
    var leaked = false
    for data in frames {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String,
              type == SpaceFileStatus.snapshotType || type == SpaceFileStatus.deltaType else { continue }
        for key in obj.keys where forbiddenPublicKeys.contains(key) { leaked = true }
        if let entries = obj["entries"] as? [[String: Any]] {
            for entry in entries {
                for key in entry.keys where forbiddenPublicKeys.contains(key) { leaked = true }
            }
        }
    }
    check(!leaked, "zero private field leak: \(label)")
}

#if DEBUG
private func runControlledHostGuestScenarios(tempDir: URL) async throws {
    let dir = tempDir.appendingPathComponent("s42a-host-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = try SharedSpaceStore(directoryURL: dir)
    let access = SharedSpaceAccessController(store: store)
    let org = SharedSpaceDeviceIdentity(deviceId: "dev-org")
    let owner = SharedSpaceDeviceIdentity(deviceId: "dev-owner")
    let observer = SharedSpaceDeviceIdentity(deviceId: "dev-obs")
    let legacy = SharedSpaceDeviceIdentity(deviceId: "dev-legacy")
    let nowMs: Int64 = 1_735_400_000_000

    let created = try access.createSpace(title: "LiveStatus", mode: .folder, organizerIdentity: org,
                                         organizerDisplayName: "Org", nowMs: nowMs)
    let spaceId = created.document.space.spaceId
    let invite = created.inviteLink
    for (ident, name, role) in [(owner, "Owner", SpaceRole.member), (observer, "Obs", SpaceRole.viewer), (legacy, "Legacy", SpaceRole.viewer)] {
        _ = try access.submitJoinRequest(spaceId: spaceId, inviteId: invite.inviteId,
                                         providedSecretHashHex: invite.inviteSecretHashHex,
                                         deviceId: ident.deviceId, publicKeyB64: ident.publicKeyB64,
                                         displayName: name, isTemporaryGuest: false, nowMs: nowMs)
        try access.admitPendingMember(spaceId: spaceId, actorDeviceId: org.deviceId,
                                      targetDeviceId: ident.deviceId, assignedRole: role, nowMs: nowMs)
    }

    var doc = try store.loadSpaceDocument(spaceId: spaceId)!
    let orgBytes = Data("organizer-original-content".utf8)
    let orgSha = P2PCrypto.bytesToHex(Data(SHA256.hash(data: orgBytes)))
    let ownerBytes = Data("owner-guest-original".utf8)
    let ownerSha = P2PCrypto.bytesToHex(Data(SHA256.hash(data: ownerBytes)))
    doc.items.append(SpaceItem(
        itemId: "org-f1", spaceId: spaceId, kind: .file, authorDeviceId: org.deviceId,
        title: "OrgFile.bin",
        file: SpaceFileMetadata(sourceDeviceId: org.deviceId, displayName: "OrgFile.bin", relativePath: "OrgFile.bin",
                                sizeBytes: UInt64(orgBytes.count), mimeType: "application/octet-stream",
                                contentVersion: "v1-org", sha256Hex: orgSha, availability: .available),
        revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
    ))
    doc.items.append(SpaceItem(
        itemId: "owner-f1", spaceId: spaceId, kind: .file, authorDeviceId: owner.deviceId,
        title: "OwnerFile.bin",
        file: SpaceFileMetadata(sourceDeviceId: owner.deviceId, displayName: "OwnerFile.bin", relativePath: "OwnerFile.bin",
                                sizeBytes: UInt64(ownerBytes.count), mimeType: "application/octet-stream",
                                contentVersion: "v1-owner", sha256Hex: ownerSha, availability: .available),
        revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
    ))
    doc.space.catalogRevision += 1
    try store.saveSpaceDocument(doc)

    let orgSource = GateFileSource()
    orgSource.setFile(path: "/org/OrgFile.bin", data: orgBytes, mtimeMs: 1000)
    let orgBinding = SpaceLocalFileBinding(
        itemId: "org-f1", spaceId: spaceId, localPath: "/org/OrgFile.bin",
        volumeIdentifier: "vol-org", volumeName: "OrgVol",
        expectedSizeBytes: UInt64(orgBytes.count), expectedModifiedAtMs: 1000,
        verifiedContentVersion: "v1-org", verifiedSha256Hex: orgSha,
        bookmarkB64: nil, readable: true, lastCheckedAtMs: nowMs
    )
    try store.saveLocalBindings([orgBinding], spaceId: spaceId)

    let host = SharedSpaceHostSession.makeForTesting(invite: invite, organizer: org.deviceId,
                                                     access: access, identity: org)
    await host.setOrganizerFileSource(orgSource)
    await host.catalogChanged(doc.space.catalogRevision)
    await host.reverifyOrganizerFiles()

    // Organizer local verification succeeded without fake connection, AND host never touched owner-f1 path.
    let orgStatus = await host.fileStatus(for: "org-f1")
    check(orgStatus?.effectiveAvailability == .available && orgStatus?.isOriginalVerified == true && orgStatus?.canStartTransfer == false,
          "host verifies organizer file locally without fake connection and keeps canStartTransfer=false")
    check(orgSource.inspectedPathList().allSatisfy { $0.hasPrefix("/org/") },
          "host never accesses filesystem for guest-owned file")

    // Grant hook succeeds for verified organizer file, fails closed for offline guest file.
    let orgGrant = try? await host.issueVerifiedTransferGrant(itemId: "org-f1", requesterDeviceId: observer.deviceId, nowMs: nowMs)
    check(orgGrant != nil, "issueVerifiedTransferGrant succeeds for verified organizer file")
    let guestGrantDenied: Bool
    do {
        _ = try await host.issueVerifiedTransferGrant(itemId: "owner-f1", requesterDeviceId: observer.deviceId, nowMs: nowMs)
        guestGrantDenied = false
    } catch {
        guestGrantDenied = true
    }
    check(guestGrantDenied, "issueVerifiedTransferGrant denies unverified/offline guest file")

    // Connect owner (v2), observer (v2), legacy (v1).
    let ownerTx1 = MockFileStatusTransport()
    let obsTx = MockFileStatusTransport()
    let legacyTx = MockFileStatusTransport()
    await host.attachTestChannel(id: owner.deviceId, nonce: "nonce-owner-1", transport: ownerTx1, verified: true, verifiedKey: owner.publicKeyB64)
    await host.attachTestChannel(id: observer.deviceId, nonce: "nonce-obs-1", transport: obsTx, verified: true, verifiedKey: observer.publicKeyB64)
    await host.attachTestChannel(id: legacy.deviceId, nonce: "nonce-leg-1", transport: legacyTx, verified: true, verifiedKey: legacy.publicKeyB64)

    _ = await host.deliverTestEvent(.dataChannelMessage(jsonObj(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])), id: owner.deviceId, nonce: "nonce-owner-1")
    _ = await host.deliverTestEvent(.dataChannelMessage(jsonObj(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])), id: observer.deviceId, nonce: "nonce-obs-1")
    _ = await host.deliverTestEvent(.dataChannelMessage(jsonObj(["type": "SPACE_SYNC_REQUEST"])), id: legacy.deviceId, nonce: "nonce-leg-1")

    // Verify legacy guest received no file_status_version and offline availability.
    let legacySnapObj = try JSONSerialization.jsonObject(with: legacyTx.allSent().first!) as! [String: Any]
    check(legacySnapObj["file_status_version"] == nil, "legacy v1 guest does not receive file_status_version")
    let legacyItems = legacySnapObj["items"] as! [[String: Any]]
    check(legacyItems.allSatisfy { ($0["availability"] as? String) == "offline" }, "legacy v1 guest keeps availability=offline")

    // Subscribe owner & observer.
    let subData = SpaceFileStatus.SubscribeFrame(accessGeneration: 1).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(subData), id: owner.deviceId, nonce: "nonce-owner-1")
    let sessionId1 = await host.testCheckSessionId(for: owner.deviceId)!
    check(sessionId1 != "nonce-owner-1", "check_session_id is distinct from transport nonce")

    _ = await host.deliverTestEvent(.dataChannelMessage(subData), id: observer.deviceId, nonce: "nonce-obs-1")

    // Foreign card report & foreign invalidate from observer MUST be rejected.
    let obsSessionId = await host.testCheckSessionId(for: observer.deviceId)!
    let spoofReport = SpaceFileStatus.ReportFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: obsSessionId,
        reports: [SpaceFileStatus.ReportItem(itemId: "owner-f1", contentVersion: "v1-owner", checkSequence: 1,
                                             health: .available, checkedAtMs: nowMs, bindingFingerprint: nil)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(spoofReport), id: observer.deviceId, nonce: "nonce-obs-1")
    check((await host.fileStatus(for: "owner-f1"))?.verificationState == .pending,
          "foreign report from observer cannot verify owner file")

    let spoofInv = SpaceFileStatus.InvalidateFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: obsSessionId,
        items: [SpaceFileStatus.InvalidateItem(itemId: "org-f1", minCheckSequence: 99)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(spoofInv), id: observer.deviceId, nonce: "nonce-obs-1")
    check((await host.fileStatus(for: "org-f1"))?.isOriginalVerified == true,
          "foreign invalidate from observer cannot affect organizer file")

    // Malformed report frame ignored safely without breaking channel.
    _ = await host.deliverTestEvent(.dataChannelMessage(jsonObj(["type": SpaceFileStatus.reportType, "bad": true])), id: owner.deviceId, nonce: "nonce-owner-1")
    check(await host.isChannelOpen(owner.deviceId, nonce: "nonce-owner-1"), "malformed file status frame does not break channel")

    // Valid report verifies owner-f1.
    let ownerRep1 = SpaceFileStatus.ReportFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessionId1,
        reports: [SpaceFileStatus.ReportItem(itemId: "owner-f1", contentVersion: "v1-owner", checkSequence: 1,
                                             health: .available, checkedAtMs: nowMs, bindingFingerprint: nil)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(ownerRep1), id: owner.deviceId, nonce: "nonce-owner-1")
    check((await host.fileStatus(for: "owner-f1"))?.isOriginalVerified == true, "valid report verifies owner-f1")

    // Relink invalidation raises sequence floor BEFORE new report arrives; late seq=2 rejected!
    let invFrame = SpaceFileStatus.InvalidateFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessionId1,
        items: [SpaceFileStatus.InvalidateItem(itemId: "owner-f1", minCheckSequence: 3)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(invFrame), id: owner.deviceId, nonce: "nonce-owner-1")
    check((await host.fileStatus(for: "owner-f1"))?.verificationState == .pending, "invalidate immediately resets status to pending")
    let staleSeq2 = SpaceFileStatus.ReportFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessionId1,
        reports: [SpaceFileStatus.ReportItem(itemId: "owner-f1", contentVersion: "v1-owner", checkSequence: 2,
                                             health: .available, checkedAtMs: nowMs, bindingFingerprint: nil)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(staleSeq2), id: owner.deviceId, nonce: "nonce-owner-1")
    check((await host.fileStatus(for: "owner-f1"))?.verificationState == .pending,
          "late report below invalidated min_check_sequence is rejected before new result arrives")
    let freshSeq3 = SpaceFileStatus.ReportFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessionId1,
        reports: [SpaceFileStatus.ReportItem(itemId: "owner-f1", contentVersion: "v1-owner", checkSequence: 3,
                                             health: .available, checkedAtMs: nowMs, bindingFingerprint: nil)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(freshSeq3), id: owner.deviceId, nonce: "nonce-owner-1")
    check((await host.fileStatus(for: "owner-f1"))?.isOriginalVerified == true, "fresh seq=3 restores verified status")

    // Channel replacement within the SAME generation requires fresh check_session_id & rejects old session report.
    let ownerTx2 = MockFileStatusTransport()
    await host.attachTestChannel(id: owner.deviceId, nonce: "nonce-owner-2", transport: ownerTx2, verified: true, verifiedKey: owner.publicKeyB64)
    _ = await host.deliverTestEvent(.dataChannelMessage(jsonObj(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])), id: owner.deviceId, nonce: "nonce-owner-2")
    _ = await host.deliverTestEvent(.dataChannelMessage(subData), id: owner.deviceId, nonce: "nonce-owner-2")
    let sessionId2 = await host.testCheckSessionId(for: owner.deviceId)!
    check(sessionId2 != sessionId1 && sessionId2 != "nonce-owner-2", "new channel in same generation gets fresh unique check_session_id")
    check((await host.fileStatus(for: "owner-f1"))?.verificationState == .pending, "reconnect in same generation starts pending")
    let oldSessionRep = SpaceFileStatus.ReportFrame(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessionId1,
        reports: [SpaceFileStatus.ReportItem(itemId: "owner-f1", contentVersion: "v1-owner", checkSequence: 4,
                                             health: .available, checkedAtMs: nowMs, bindingFingerprint: nil)]
    ).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(oldSessionRep), id: owner.deviceId, nonce: "nonce-owner-2")
    check((await host.fileStatus(for: "owner-f1"))?.verificationState == .pending, "old check_session_id report rejected on new channel")

    // Late-subscribing observer receives full current snapshot with zero private field leaks.
    let lateObsTx = MockFileStatusTransport()
    await host.attachTestChannel(id: "dev-late", nonce: "nonce-late", transport: lateObsTx, verified: true, verifiedKey: observer.publicKeyB64)
    assertNoPrivateLeak(in: obsTx.allSent(), label: "observer wire frames")
    check(legacyTx.allSent().allSatisfy { data in
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = obj["type"] as? String else { return false }
        return !SpaceFileStatus.isFileStatusMessageType(t)
    }, "legacy v1 guest receives zero SPACE_FILE_STATUS_* frames")

    // Revocation bumps generation, tombstones owner's file via invalidateAccess (S4.1 priority 6: unpublished/item_deleted),
    // and blocks grant hook.
    try access.denyOrRevokeMember(spaceId: spaceId, actorDeviceId: org.deviceId, targetDeviceId: owner.deviceId, nowMs: nowMs)
    let revokedDoc = try store.loadSpaceDocument(spaceId: spaceId)!
    await host.closeTestChannel(owner.deviceId)
    await host.catalogChanged(revokedDoc.space.catalogRevision)
    let revokedStatus = await host.fileStatus(for: "owner-f1")
    check(revokedStatus?.effectiveAvailability == .unpublished && revokedStatus?.reason == .itemDeleted
          && revokedStatus?.isOriginalVerified == false && revokedStatus?.canStartTransfer == false,
          "revoking owner via denyOrRevokeMember sets owner-f1 to unpublished/item_deleted")
    let orgAfterRevoke = await host.fileStatus(for: "org-f1")
    check(orgAfterRevoke?.effectiveAvailability == .available || orgAfterRevoke?.verificationState == .pending,
          "revoking owner does not mark organizer file as unpublished")

    // Also verify S4.1 priority 9: non-deleted file owned by a stale-generation member reports access_denied/owner_access_denied.
    var nonDeletedRevokedDoc = try store.loadSpaceDocument(spaceId: spaceId)!
    if let idx = nonDeletedRevokedDoc.items.firstIndex(where: { $0.itemId == "owner-f1" }) {
        nonDeletedRevokedDoc.items[idx].deleted = false
        nonDeletedRevokedDoc.items[idx].file?.availability = .available
        nonDeletedRevokedDoc.space.catalogRevision += 1
        try store.saveSpaceDocument(nonDeletedRevokedDoc)
        await host.catalogChanged(nonDeletedRevokedDoc.space.catalogRevision)
    }
    let ownerDeniedStatus = await host.fileStatus(for: "owner-f1")
    check(ownerDeniedStatus?.effectiveAvailability == .accessDenied && ownerDeniedStatus?.reason == .ownerAccessDenied,
          "non-deleted file of revoked owner reports access_denied/owner_access_denied")

    // Stopped host rejects grant even if caller passes stale organizerOnline: true.
    await host.stop()
    let stoppedPrep = await host.prepareFileDownload(itemId: "org-f1", requesterDeviceId: observer.deviceId, organizerOnline: true, nowMs: nowMs)
    check(stoppedPrep.reason == .organizerOffline && !stoppedPrep.canRequestDownload,
          "stopped host overrides stale organizerOnline=true")
    let stoppedGrantDenied: Bool
    do {
        _ = try await host.issueVerifiedTransferGrant(itemId: "org-f1", requesterDeviceId: observer.deviceId, organizerOnline: true, nowMs: nowMs)
        stoppedGrantDenied = false
    } catch {
        stoppedGrantDenied = true
    }
    check(stoppedGrantDenied, "stopped host rejects issueVerifiedTransferGrant even with stale organizerOnline=true")
}

private func runSlowGuestAndBoundaryTests(tempDir: URL) async throws {
    let dir = tempDir.appendingPathComponent("s42a-slow-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = try SharedSpaceStore(directoryURL: dir)
    let access = SharedSpaceAccessController(store: store)
    let org = SharedSpaceDeviceIdentity(deviceId: "dev-org")
    let owner = SharedSpaceDeviceIdentity(deviceId: "dev-owner")
    let slowObs = SharedSpaceDeviceIdentity(deviceId: "dev-slow")
    let fastObs = SharedSpaceDeviceIdentity(deviceId: "dev-fast")
    let nowMs: Int64 = 1_735_400_000_000

    let created = try access.createSpace(title: "SlowGuest", mode: .folder, organizerIdentity: org,
                                         organizerDisplayName: "Org", nowMs: nowMs)
    let spaceId = created.document.space.spaceId
    let invite = created.inviteLink
    for (ident, name, role) in [(owner, "Owner", SpaceRole.member), (slowObs, "Slow", SpaceRole.viewer), (fastObs, "Fast", SpaceRole.viewer)] {
        _ = try access.submitJoinRequest(spaceId: spaceId, inviteId: invite.inviteId,
                                         providedSecretHashHex: invite.inviteSecretHashHex,
                                         deviceId: ident.deviceId, publicKeyB64: ident.publicKeyB64,
                                         displayName: name, isTemporaryGuest: false, nowMs: nowMs)
        try access.admitPendingMember(spaceId: spaceId, actorDeviceId: org.deviceId,
                                      targetDeviceId: ident.deviceId, assignedRole: role, nowMs: nowMs)
    }

    var doc = try store.loadSpaceDocument(spaceId: spaceId)!
    for i in 0..<80 {
        doc.items.append(SpaceItem(
            itemId: "sf-\(i)", spaceId: spaceId, kind: .file, authorDeviceId: owner.deviceId,
            title: "File\(i).bin",
            file: SpaceFileMetadata(sourceDeviceId: owner.deviceId, displayName: "File\(i).bin", relativePath: "File\(i).bin",
                                    sizeBytes: 100, mimeType: "application/octet-stream",
                                    contentVersion: "v1", sha256Hex: nil, availability: .available),
            revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
        ))
    }
    doc.space.catalogRevision += 1
    try store.saveSpaceDocument(doc)

    let host = SharedSpaceHostSession.makeForTesting(invite: invite, organizer: org.deviceId,
                                                     access: access, identity: org)
    let ownerTx = MockFileStatusTransport()
    let slowTx = MockFileStatusTransport()
    let fastTx = MockFileStatusTransport()
    await host.attachTestChannel(id: owner.deviceId, nonce: "n-o", transport: ownerTx, verified: true, verifiedKey: owner.publicKeyB64)
    await host.attachTestChannel(id: slowObs.deviceId, nonce: "n-s", transport: slowTx, verified: true, verifiedKey: slowObs.publicKeyB64)
    await host.attachTestChannel(id: fastObs.deviceId, nonce: "n-f", transport: fastTx, verified: true, verifiedKey: fastObs.publicKeyB64)

    let syncV2 = jsonObj(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])
    let subV1 = SpaceFileStatus.SubscribeFrame(accessGeneration: 1).encoded()!
    for (id, nonce) in [(owner.deviceId, "n-o"), (slowObs.deviceId, "n-s"), (fastObs.deviceId, "n-f")] {
        _ = await host.deliverTestEvent(.dataChannelMessage(syncV2), id: id, nonce: nonce)
        _ = await host.deliverTestEvent(.dataChannelMessage(subV1), id: id, nonce: nonce)
    }
    let ownerSession = await host.testCheckSessionId(for: owner.deviceId)!

    // Simulate backpressured slow guest; flood > maxSubscriberQueueFrames distinct delta updates.
    slowTx.setBufferedAmount(SpaceFileStatus.Limits.transportHighWaterBytes + 1)
    let fastBefore = fastTx.allSent().count
    for seq in 1...70 {
        let rep = SpaceFileStatus.ReportFrame(
            spaceId: spaceId, accessGeneration: 1, checkSessionId: ownerSession,
            reports: [SpaceFileStatus.ReportItem(
                itemId: "sf-\(seq - 1)", contentVersion: "v1", checkSequence: 1,
                health: .available, checkedAtMs: nowMs + Int64(seq), bindingFingerprint: nil
            )]
        ).encoded()!
        _ = await host.deliverTestEvent(.dataChannelMessage(rep), id: owner.deviceId, nonce: "n-o")
    }
    let metrics = await host.fileStatusMetrics()
    check(metrics.maxSubscriberQueueFrames <= SpaceFileStatus.Limits.maxSubscriberQueueFrames
          && metrics.maxSubscriberQueueBytes <= SpaceFileStatus.Limits.maxSubscriberQueueBytes
          && metrics.subscriberQueueOverflows >= 1,
          "slow guest triggers bounded queue overflow without exceeding limits")
    check(fastTx.allSent().count == fastBefore + 70, "healthy observer keeps receiving live deltas while slow guest overflows")

    // Drain slow guest -> host emits fresh resync snapshot.
    let slowBeforeDrain = slowTx.allSent().count
    slowTx.setBufferedAmount(0)
    _ = await host.deliverTestEvent(.bufferedAmountLow, id: slowObs.deviceId, nonce: "n-s")
    let slowAfterDrain = slowTx.allSent()
    let gotResyncSnapshot = slowAfterDrain.dropFirst(slowBeforeDrain).contains { data in
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["type"] as? String == SpaceFileStatus.snapshotType
    }
    check(gotResyncSnapshot, "slow guest receives fresh resync snapshot after transport drains")

    // Verify exact frame budget packing (maxFrameBytes = 1024).
    var entries: [SpaceFileStatus.PublicEntry] = []
    for i in 0..<50 {
        entries.append(SpaceFileStatus.PublicEntry(
            itemId: "pkt-\(i)", contentVersion: "v1",
            effectiveAvailability: .ownerOffline, verificationState: .pending,
            reason: .verificationPending, failedHealth: nil
        ))
    }
    let built = SpaceFileStatus.buildDeltaFrames(
        spaceId: spaceId, accessGeneration: 1, startSeq: 0,
        entries: entries, removedItemIds: [], maxFrameBytes: 1024
    )
    check(built != nil && built!.frames.count > 1 && built!.frames.allSatisfy { $0.count <= 1024 },
          "delta packer enforces strict per-frame byte budget")
    await host.stop()
}

private func runBenchmark10000LiveStatus(tempDir: URL) async throws {
    let dir = tempDir.appendingPathComponent("s42a-bench10k-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = try SharedSpaceStore(directoryURL: dir)
    let access = SharedSpaceAccessController(store: store)
    let org = SharedSpaceDeviceIdentity(deviceId: "dev-org")
    let ownerA = SharedSpaceDeviceIdentity(deviceId: "dev-a")
    let ownerB = SharedSpaceDeviceIdentity(deviceId: "dev-b")
    let viewer = SharedSpaceDeviceIdentity(deviceId: "dev-v")
    let nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)

    let created = try access.createSpace(title: "Bench10k", mode: .board, organizerIdentity: org,
                                         organizerDisplayName: "Org", nowMs: nowMs)
    let spaceId = created.document.space.spaceId
    let invite = created.inviteLink
    for (ident, name, role) in [(ownerA, "A", SpaceRole.member), (ownerB, "B", SpaceRole.member), (viewer, "V", SpaceRole.viewer)] {
        _ = try access.submitJoinRequest(spaceId: spaceId, inviteId: invite.inviteId,
                                         providedSecretHashHex: invite.inviteSecretHashHex,
                                         deviceId: ident.deviceId, publicKeyB64: ident.publicKeyB64,
                                         displayName: name, isTemporaryGuest: false, nowMs: nowMs)
        try access.admitPendingMember(spaceId: spaceId, actorDeviceId: org.deviceId,
                                      targetDeviceId: ident.deviceId, assignedRole: role, nowMs: nowMs)
    }

    var doc = try store.loadSpaceDocument(spaceId: spaceId)!
    doc.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: [
        SpaceCanvasZone(zoneId: "z-bench", title: "BenchZone", authorDeviceId: org.deviceId, revision: 1,
                        boardPosition: SpaceBoardPosition(x: 0, y: 0, width: 500, height: 300, zIndex: 1))
    ])
    for i in 0..<5_000 {
        doc.items.append(SpaceItem(
            itemId: "a-\(i)", spaceId: spaceId, kind: .file, authorDeviceId: ownerA.deviceId,
            title: "A\(i).bin",
            file: SpaceFileMetadata(sourceDeviceId: ownerA.deviceId, displayName: "A\(i).bin", relativePath: "A\(i).bin",
                                    sizeBytes: 128, mimeType: "application/octet-stream",
                                    contentVersion: "v1", sha256Hex: nil, availability: .available),
            boardPosition: SpaceBoardPosition(x: Double(i % 50) * 10, y: Double(i / 50) * 10, width: 8, height: 8, zIndex: 2),
            revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
        ))
    }
    for i in 0..<3_000 {
        doc.items.append(SpaceItem(
            itemId: "b-\(i)", spaceId: spaceId, kind: .file, authorDeviceId: ownerB.deviceId,
            title: "B\(i).bin",
            file: SpaceFileMetadata(sourceDeviceId: ownerB.deviceId, displayName: "B\(i).bin", relativePath: "B\(i).bin",
                                    sizeBytes: 128, mimeType: "application/octet-stream",
                                    contentVersion: "v1", sha256Hex: nil, availability: .available),
            boardPosition: SpaceBoardPosition(x: Double(i % 50) * 10, y: 1200 + Double(i / 50) * 10, width: 8, height: 8, zIndex: 2),
            revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
        ))
    }
    for i in 0..<2_000 {
        doc.items.append(SpaceItem(
            itemId: "n-\(i)", spaceId: spaceId, kind: i % 2 == 0 ? .note : .link, authorDeviceId: org.deviceId,
            title: "N\(i)", noteText: i % 2 == 0 ? "ok" : nil, linkURL: i % 2 == 1 ? "https://example.com" : nil,
            boardPosition: SpaceBoardPosition(x: Double(i % 50) * 10, y: 2400 + Double(i / 50) * 10, width: 8, height: 8, zIndex: 2),
            revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false
        ))
    }
    doc.space.catalogRevision += 1
    try store.saveSpaceDocument(doc)
    let docPath = dir.appendingPathComponent("spaces/\(spaceId).json")
    let docBefore = try Data(contentsOf: docPath)

    let host = SharedSpaceHostSession.makeForTesting(invite: invite, organizer: org.deviceId,
                                                     access: access, identity: org)
    let txA = MockFileStatusTransport()
    let txB = MockFileStatusTransport()
    let txV = MockFileStatusTransport()
    await host.attachTestChannel(id: ownerA.deviceId, nonce: "nb-a", transport: txA, verified: true, verifiedKey: ownerA.publicKeyB64, catalogVersion: 2)
    await host.attachTestChannel(id: ownerB.deviceId, nonce: "nb-b", transport: txB, verified: true, verifiedKey: ownerB.publicKeyB64, catalogVersion: 2)
    await host.attachTestChannel(id: viewer.deviceId, nonce: "nb-v", transport: txV, verified: true, verifiedKey: viewer.publicKeyB64, catalogVersion: 2)

    // Complete one catalog v2 sync on viewer to enable its cursor channel and organizer cursorOwner.
    var syncReq = jsonObj(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])
    var viewerSyncPages = 0
    while true {
        _ = txV.popSent()
        _ = await host.deliverTestEvent(.dataChannelMessage(syncReq), id: viewer.deviceId, nonce: "nb-v")
        viewerSyncPages += 1
        let pageData = txV.popSent().last!
        let pageObj = try JSONSerialization.jsonObject(with: pageData) as! [String: Any]
        guard let next = pageObj["next"] as? Int else { break }
        syncReq = jsonObj([
            "type": "SPACE_SYNC_REQUEST",
            "catalog_version": 2,
            "offset": next,
            "revision": pageObj["revision"] as! String,
            "access_generation": pageObj["access_generation"] as! String,
        ])
    }

    let subV1 = SpaceFileStatus.SubscribeFrame(accessGeneration: 1).encoded()!
    _ = await host.deliverTestEvent(.dataChannelMessage(subV1), id: ownerA.deviceId, nonce: "nb-a")
    _ = await host.deliverTestEvent(.dataChannelMessage(subV1), id: ownerB.deviceId, nonce: "nb-b")
    _ = await host.deliverTestEvent(.dataChannelMessage(subV1), id: viewer.deviceId, nonce: "nb-v")
    let sessA = await host.testCheckSessionId(for: ownerA.deviceId)!

    // Measure local verification time separately from status delivery time.
    let memSource = GateFileSource()
    let samplePayload = Data("bench-file".utf8)
    var jobs: [(SpaceItem, SpaceLocalFileBinding)] = []
    jobs.reserveCapacity(5_000)
    for i in 0..<5_000 {
        let p = "/bench/a-\(i).bin"
        memSource.setFile(path: p, data: samplePayload, mtimeMs: 1000)
        let item = doc.items.first { $0.itemId == "a-\(i)" }!
        let b = SpaceLocalFileBinding(
            itemId: item.itemId, spaceId: spaceId, localPath: p,
            volumeIdentifier: "vol-bench", volumeName: "Bench",
            expectedSizeBytes: UInt64(samplePayload.count), expectedModifiedAtMs: 1000,
            verifiedContentVersion: "v1", verifiedSha256Hex: nil,
            bookmarkB64: nil, readable: true, lastCheckedAtMs: nowMs
        )
        jobs.append((item, b))
    }

    // Run cursor publish & organizer drag grab/preview/cancel CONCURRENTLY with 5,000-file async verification.
    let cursorReceived = CheckState()
    await host.setCursorHandler { _, _ in cursorReceived.record(true, "cursor") }
    let tVerify = DispatchTime.now().uptimeNanoseconds
    let verifyTask = Task {
        await SpaceFileStatus.runBoundedVerifications(items: jobs) { item, binding in
            await SharedSpaceOriginalVerifier.verifyOwnedOriginalAsync(
                spaceId: spaceId, item: item, localDeviceId: ownerA.deviceId,
                binding: binding, connectionId: sessA, accessGeneration: 1,
                checkSequence: 1, nowMs: nowMs, fileSource: memSource
            )
        }
    }
    let dragToken = await host.beginOrganizerZoneDrag(zoneId: "z-bench", revision: 1)
    var dragPreviewOk = false
    if let dragToken {
        dragPreviewOk = await host.previewOrganizerDrag(token: dragToken, point: .init(x: 42, y: 84))
        _ = await host.cancelOrganizerDrag(token: dragToken)
    }
    let cursorOk = await host.publishCursor(.init(x: 10, y: 20))
    let verifiedOutcomes = await verifyTask.value
    let verifyMs = Double(DispatchTime.now().uptimeNanoseconds - tVerify) / 1_000_000.0
    check(verifiedOutcomes.count == 5_000, "10k bench verified 5000 files off-actor")
    check(dragPreviewOk && cursorOk && !txV.allCursors().isEmpty,
          "10k bench cursor delivery and organizer drag both succeed during 5000-file async verification")

    // Pack and deliver Owner A's 5,000 reports to host.
    var reportItems: [SpaceFileStatus.ReportItem] = []
    reportItems.reserveCapacity(5_000)
    for outcome in verifiedOutcomes {
        if case .checked(let rep, _) = outcome {
            reportItems.append(SpaceFileStatus.ReportItem(
                itemId: rep.itemId, contentVersion: rep.contentVersion,
                checkSequence: rep.checkSequence, health: rep.health,
                checkedAtMs: rep.checkedAtMs, bindingFingerprint: rep.bindingFingerprint
            ))
        }
    }
    let packed = SpaceFileStatus.packReportFrames(
        spaceId: spaceId, accessGeneration: 1, checkSessionId: sessA,
        reports: reportItems, maxFrameBytes: SpaceFileStatus.Limits.maxFrameBytes
    )!

    _ = txV.popSent()
    let tDeliver = DispatchTime.now().uptimeNanoseconds
    for frame in packed {
        _ = await host.deliverTestEvent(.dataChannelMessage(frame), id: ownerA.deviceId, nonce: "nb-a")
    }
    let deliverMs = Double(DispatchTime.now().uptimeNanoseconds - tDeliver) / 1_000_000.0
    let recoverFrames = txV.popSent()
    let maxRecoverBytes = recoverFrames.map(\.count).max() ?? 0
    let totalRecoverBytes = recoverFrames.reduce(0) { $0 + $1.count }

    // Disconnect Owner A and measure time + frames.
    let tDisc = DispatchTime.now().uptimeNanoseconds
    await host.closeTestChannel(ownerA.deviceId)
    let discMs = Double(DispatchTime.now().uptimeNanoseconds - tDisc) / 1_000_000.0
    let discFrames = txV.popSent()
    let maxDiscBytes = discFrames.map(\.count).max() ?? 0
    let totalDiscBytes = discFrames.reduce(0) { $0 + $1.count }

    let metrics = await host.fileStatusMetrics()
    let docAfter = try Data(contentsOf: docPath)
    check(docBefore == docAfter && metrics.documentWrites == 0, "10k live status bench: 0 doc writes and disk unchanged")
    check(metrics.documentLoads <= 2, "10k live status bench: minimal doc loads (\(metrics.documentLoads))")
    check(maxRecoverBytes <= SpaceFileStatus.Limits.maxFrameBytes && maxDiscBytes <= SpaceFileStatus.Limits.maxFrameBytes,
          "10k live status bench: all frames within maxFrameBytes")
    check(!discFrames.isEmpty && !recoverFrames.isEmpty, "10k live status bench: observer received disconnect & recovery deltas")
    check(metrics.maxSubscriberQueueFrames <= SpaceFileStatus.Limits.maxSubscriberQueueFrames,
          "10k live status bench: queue within frame cap")
    assertNoPrivateLeak(in: discFrames + recoverFrames, label: "10k bench observer frames")

    await host.stop()
    print(String(format: "BENCH-S42A 10000 cards: initialViewerCatalogPages=%d docLoads=%d docWrites=%d verify5000=%.2fms deliver5000=%.2fms recoverFrames=%d maxRecoverB=%d totalRecoverB=%d disconnect=%.2fms discFrames=%d maxDiscB=%d totalDiscB=%d maxQueueF=%d maxQueueB=%d syncPagesAfterStatus=0",
                 viewerSyncPages, metrics.documentLoads, metrics.documentWrites, verifyMs, deliverMs,
                 recoverFrames.count, maxRecoverBytes, totalRecoverBytes,
                 discMs, discFrames.count, maxDiscBytes, totalDiscBytes,
                 metrics.maxSubscriberQueueFrames, metrics.maxSubscriberQueueBytes))
}

private func runGuestHungCheckAndRelinkTest() async throws {
    let invite = try SharedSpaceInviteLink.generate(
        spaceId: "sp-hung-test",
        inviteId: "inv-hung-test",
        originURL: URL(string: "http://127.0.0.1:1")!
    )
    let owner = SharedSpaceDeviceIdentity(deviceId: "dev-hung-owner")
    let guest = try SharedSpaceGuestSession(link: invite, name: "HungOwner", pin: "0000", identity: owner)
    let source = GateFileSource()
    let data1 = Data("old-bytes".utf8)
    let data2 = Data("new-bytes".utf8)
    source.setFile(path: "/local/h1.bin", data: data1, mtimeMs: 1000)
    source.setFile(path: "/local/h2.bin", data: data2, mtimeMs: 2000)
    source.setBlocked(true)
    await guest.setLocalFileSource(source)

    let binding1 = SpaceLocalFileBinding(
        itemId: "hf-1", spaceId: "sp-hung-test", localPath: "/local/h1.bin",
        volumeIdentifier: "vol-1", volumeName: "V1",
        expectedSizeBytes: UInt64(data1.count), expectedModifiedAtMs: 1000,
        verifiedContentVersion: "v1", verifiedSha256Hex: nil,
        bookmarkB64: nil, readable: true, lastCheckedAtMs: 1000
    )
    await guest.setLocalFileBindings([binding1])

    let tx = MockFileStatusTransport()
    let task = Task {
        try? await guest.runCatalogForTesting(role: .member, transport: tx)
    }
    try await Task.sleep(for: .milliseconds(30))
    tx.injectIncoming(jsonObj([
        "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "file_status_version": 1,
        "space_id": "sp-hung-test", "access_generation": "1", "revision": "1",
        "space": ["title": "Hung", "preferred_view": "board"],
        "offset": 0, "next": NSNull(), "zones": [],
        "items": [[
            "item_id": "hf-1", "kind": "file", "author_device_id": owner.deviceId,
            "title": "H1", "file_size_bytes": data1.count, "availability": "offline",
            "item_revision": "1", "access_generation": "1",
        ]],
    ]))
    try await Task.sleep(for: .milliseconds(30))
    tx.injectIncoming(SpaceFileStatus.SessionFrame(
        spaceId: "sp-hung-test", accessGeneration: 1, checkSessionId: "fchk-hung"
    ).encoded()!)
    tx.injectIncoming(SpaceFileStatus.SnapshotFrame(
        spaceId: "sp-hung-test", accessGeneration: 1, snapshotId: 1, statusSeq: 1,
        pageIndex: 0, totalPages: 1,
        entries: [SpaceFileStatus.PublicEntry(
            itemId: "hf-1", contentVersion: "v1",
            effectiveAvailability: .ownerOffline, verificationState: .pending,
            reason: .verificationPending, failedHealth: nil
        )]
    ).encoded()!)
    // Let check #1 start and block on GateFileSource.
    try await Task.sleep(for: .milliseconds(40))
    // Now relink BEFORE check #1 finishes!
    let binding2 = SpaceLocalFileBinding(
        itemId: "hf-1", spaceId: "sp-hung-test", localPath: "/local/h2.bin",
        volumeIdentifier: "vol-1", volumeName: "V1",
        expectedSizeBytes: UInt64(data2.count), expectedModifiedAtMs: 2000,
        verifiedContentVersion: "v1", verifiedSha256Hex: nil,
        bookmarkB64: nil, readable: true, lastCheckedAtMs: 2000
    )
    await guest.relinkOrUpdateLocalBinding(binding2)
    // Now unblock all checks.
    source.setBlocked(false)
    source.releaseAll(count: 16)
    try await Task.sleep(for: .milliseconds(80))

    let sent = tx.allSent()
    let invFrames = sent.compactMap { SpaceFileStatus.InvalidateFrame.decode($0) }
    let repFrames = sent.compactMap { SpaceFileStatus.ReportFrame.decode($0) }
    check(!invFrames.isEmpty && invFrames[0].items.first?.minCheckSequence == 2,
          "guest relink during hung check sends SPACE_FILE_STATUS_INVALIDATE with min_check_sequence=2")
    let allReports = repFrames.flatMap(\.reports)
    check(!allReports.isEmpty && allReports.allSatisfy { $0.checkSequence >= 2 && $0.bindingFingerprint == binding2.bindingFingerprint },
          "hung old check report is discarded after relink and only new binding report is sent")
    await guest.stop()
    task.cancel()
}
#endif

@main
enum VerifySpaceFileAvailabilityMain {
    static func main() async {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-s41-swift-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            try runFixtureVectors()
            try runDiskAndEngineTests(tempDir: tempDir)
            try runBenchmark10000(tempDir: tempDir)
            try runFileStatusVectors()
            try runTransferControlVectors()
            #if DEBUG
            try await runControlledHostGuestScenarios(tempDir: tempDir)
            try await runSlowGuestAndBoundaryTests(tempDir: tempDir)
            try await runGuestHungCheckAndRelinkTest()
            try await runBenchmark10000LiveStatus(tempDir: tempDir)
            #endif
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
