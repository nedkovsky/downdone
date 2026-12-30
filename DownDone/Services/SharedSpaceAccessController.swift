import CryptoKit
import Foundation

enum SharedSpaceAccessError: Error, Equatable, Sendable {
    case spaceNotFound
    case spaceExpired
    case spaceClosed
    case spacePaused
    case inviteNotFound
    case inviteRevoked
    case inviteExpired
    case invalidInviteSecret
    case participantLimitReached
    case unauthorizedRole
    case notAdmitted
    case staleAccessGeneration
    case cannotAssignOrganizerRole
    case memberNotFound
}

enum SpaceZonePermission: Sendable {
    case createZone
    case moveSharedObject
    case manageZone
}

enum SharedSpaceAccessAction: Sendable {
    case readCatalog
    case downloadFile
    case addOwnItem
    case editOwnItem
    case unpublishOwnItem
    case unpublishOtherItem
    case replaceOtherOriginal
    case manageInvites
    case changeRoles
    case removeMember
    case saveSpace
    case closeSpace
}

struct CreatedSharedSpaceResult: Sendable {
    let document: SharedSpaceDocument
    let inviteLink: SharedSpaceInviteLink
}

/// Authoritative organizer-side access, expiration, invite, and role enforcement controller.
final class SharedSpaceAccessController: @unchecked Sendable {
    private let store: SharedSpaceStore
    private let limits: SharedSpaceLimits
    private var lock: NSLock { store.catalogLock }
    /// In-memory map of `(spaceId, inviteId) -> sha256Hex(secret)` for organizer verification.
    private var inviteSecretHashes: [String: String] = [:]

    var spaceStore: SharedSpaceStore { store }

    init(store: SharedSpaceStore, limits: SharedSpaceLimits = .current) {
        self.store = store
        self.limits = limits
    }

    @discardableResult
    func createSpace(
        title: String,
        mode: SpaceMode,
        organizerIdentity: SharedSpaceDeviceIdentity,
        organizerDisplayName: String,
        deviceLabel: String? = nil,
        lifetimeSeconds: Int64? = nil,
        originURL: URL = P2PShareConstants.defaultBaseURL,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> CreatedSharedSpaceResult {
        lock.lock()
        defer { lock.unlock() }

        let cleanTitle = try SharedSpaceValidator.validateTitle(title, limits: limits)
        let cleanName = try SharedSpaceValidator.validateDeviceName(organizerDisplayName, limits: limits)

        let expiresAtMs: Int64?
        switch mode {
        case .folder:
            expiresAtMs = nil
        case .board:
            let ttl = lifetimeSeconds ?? limits.defaultBoardLifetimeSeconds
            try SharedSpaceValidator.validateBoardLifetime(ttl, limits: limits)
            expiresAtMs = nowMs + ttl * 1000
        }

        let spaceId = "sp-" + P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 12))
        let inviteId = "inv-" + P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 9))
        let inviteLink = try SharedSpaceInviteLink.generate(
            spaceId: spaceId,
            inviteId: inviteId,
            originURL: originURL
        )

        let space = SharedSpace(
            spaceId: spaceId,
            title: cleanTitle,
            organizerDeviceId: organizerIdentity.deviceId,
            mode: mode,
            preferredView: mode == .board ? .board : .list,
            state: .active,
            createdAtMs: nowMs,
            expiresAtMs: expiresAtMs,
            catalogRevision: 1,
            accessGeneration: 1,
            lastSyncedAtMs: nowMs
        )
        let orgMember = SpaceDeviceMember(
            deviceId: organizerIdentity.deviceId,
            publicKeyB64: organizerIdentity.publicKeyB64,
            displayName: cleanName,
            deviceLabel: deviceLabel,
            role: .organizer,
            status: .approved,
            isTemporaryGuest: false,
            joinedAtMs: nowMs,
            lastSeenAtMs: nowMs,
            accessGeneration: 1
        )
        let inviteRecord = SpaceInviteRecord(
            inviteId: inviteId,
            spaceId: spaceId,
            defaultRole: .viewer,
            createdAtMs: nowMs,
            expiresAtMs: expiresAtMs,
            revoked: false
        )
        let doc = SharedSpaceDocument(
            space: space,
            members: [orgMember],
            items: [],
            opLog: [],
            invites: [inviteRecord]
        )
        try store.saveSpaceDocument(doc)
        inviteSecretHashes[Self.inviteKey(spaceId: spaceId, inviteId: inviteId)] = inviteLink.inviteSecretHashHex
        return CreatedSharedSpaceResult(document: doc, inviteLink: inviteLink)
    }

    /// Restore only from trusted local storage, never from a joining peer.
    func registerInviteSecretHash(_ hashHex: String, spaceId: String, inviteId: String) {
        guard hashHex.utf8.count == 64, hashHex.allSatisfy({ $0.isHexDigit }) else { return }
        lock.lock()
        defer { lock.unlock() }
        inviteSecretHashes[Self.inviteKey(spaceId: spaceId, inviteId: inviteId)] = hashHex
    }

    func rotateInvite(
        spaceId: String,
        actorDeviceId: String,
        originURL: URL = P2PShareConstants.defaultBaseURL,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceInviteLink {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)

        for idx in doc.invites.indices where !doc.invites[idx].revoked {
            doc.invites[idx].revoked = true
            inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: doc.invites[idx].inviteId))
        }

        let newInviteId = "inv-" + P2PCrypto.base64UrlEncode(P2PCrypto.randomBytes(count: 9))
        let newLink = try SharedSpaceInviteLink.generate(spaceId: spaceId, inviteId: newInviteId, originURL: originURL)
        doc.invites.append(
            SpaceInviteRecord(
                inviteId: newInviteId,
                spaceId: spaceId,
                defaultRole: .viewer,
                createdAtMs: nowMs,
                expiresAtMs: doc.space.expiresAtMs,
                revoked: false
            )
        )
        try store.saveSpaceDocument(doc)
        inviteSecretHashes[Self.inviteKey(spaceId: spaceId, inviteId: newInviteId)] = newLink.inviteSecretHashHex
        return newLink
    }

    func revokeInvite(spaceId: String, inviteId: String, actorDeviceId: String, nowMs: Int64) throws {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)
        guard let idx = doc.invites.firstIndex(where: { $0.inviteId == inviteId }) else {
            throw SharedSpaceAccessError.inviteNotFound
        }
        doc.invites[idx].revoked = true
        inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: inviteId))
        try store.saveSpaceDocument(doc)
    }

    @discardableResult
    func submitJoinRequest(
        spaceId: String,
        inviteId: String,
        providedSecretHashHex: String?,
        deviceId: String,
        publicKeyB64: String,
        displayName: String,
        deviceLabel: String? = nil,
        isTemporaryGuest: Bool,
        nowMs: Int64
    ) throws -> SpaceDeviceMember {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try SharedSpaceValidator.validateIdentifier(deviceId, field: "device_id")
        let cleanName = try SharedSpaceValidator.validateDeviceName(displayName, limits: limits)

        guard let invite = doc.invites.first(where: { $0.inviteId == inviteId }) else {
            throw SharedSpaceAccessError.inviteNotFound
        }
        guard !invite.revoked else {
            throw SharedSpaceAccessError.inviteRevoked
        }
        if let invExp = invite.expiresAtMs, nowMs >= invExp {
            throw SharedSpaceAccessError.inviteExpired
        }
        guard let expectedHash = inviteSecretHashes[Self.inviteKey(spaceId: spaceId, inviteId: inviteId)],
              let provided = providedSecretHashHex,
              constantTimeEqualHex(expectedHash, provided) else {
            throw SharedSpaceAccessError.invalidInviteSecret
        }

        // This entry point only creates pending applications. Restoring a trusted
        // session requires separate proof of possession of its pinned signing key.
        guard deviceId != doc.space.organizerDeviceId,
              let bytes = try? P2PCrypto.base64UrlDecode(publicKeyB64),
              P2PCrypto.base64UrlEncode(bytes) == publicKeyB64,
              (try? P256.Signing.PublicKey(x963Representation: bytes)) != nil,
              !doc.members.contains(where: { $0.publicKeyB64 == publicKeyB64 && $0.deviceId != deviceId }) else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        if let existing = doc.members.first(where: { $0.deviceId == deviceId }) {
            guard existing.status == .pending, existing.publicKeyB64 == publicKeyB64,
                  existing.accessGeneration == doc.space.accessGeneration else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            return existing
        }
        let activeMembersCount = doc.members.filter { $0.status == .approved || $0.status == .pending }.count
        guard activeMembersCount < limits.maxParticipants else {
            throw SharedSpaceAccessError.participantLimitReached
        }

        // Security invariant: join requests always start as pending viewer regardless of client claim.
        let member = SpaceDeviceMember(
            deviceId: deviceId,
            publicKeyB64: publicKeyB64,
            displayName: cleanName,
            deviceLabel: deviceLabel,
            role: .viewer,
            status: .pending,
            isTemporaryGuest: isTemporaryGuest,
            joinedAtMs: nowMs,
            lastSeenAtMs: nowMs,
            accessGeneration: doc.space.accessGeneration
        )
        doc.members.append(member)
        try store.saveSpaceDocument(doc)
        return member
    }

    @discardableResult
    func admitPendingMember(
        spaceId: String,
        actorDeviceId: String,
        targetDeviceId: String,
        assignedRole: SpaceRole = .viewer,
        nowMs: Int64
    ) throws -> SpaceDeviceMember {
        lock.lock()
        defer { lock.unlock() }

        guard assignedRole != .organizer else {
            throw SharedSpaceAccessError.cannotAssignOrganizerRole
        }
        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)

        guard let idx = doc.members.firstIndex(where: { $0.deviceId == targetDeviceId }) else {
            throw SharedSpaceAccessError.memberNotFound
        }
        guard targetDeviceId != doc.space.organizerDeviceId, doc.members[idx].status == .pending,
              doc.members[idx].accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        doc.members[idx].status = .approved
        doc.members[idx].role = assignedRole
        doc.members[idx].lastSeenAtMs = nowMs
        doc.members[idx].accessGeneration = doc.space.accessGeneration
        let admitted = doc.members[idx]
        try store.saveSpaceDocument(doc)
        return admitted
    }

    func denyOrRevokeMember(
        spaceId: String,
        actorDeviceId: String,
        targetDeviceId: String,
        nowMs: Int64
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)
        guard targetDeviceId != doc.space.organizerDeviceId else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        guard let idx = doc.members.firstIndex(where: { $0.deviceId == targetDeviceId }) else {
            throw SharedSpaceAccessError.memberNotFound
        }
        let wasApproved = doc.members[idx].status == .approved
        doc.members[idx].status = .revoked
        doc.members[idx].lastSeenAtMs = nowMs
        if wasApproved { try invalidateAccess(&doc, removed: [targetDeviceId]) }
        try store.saveSpaceDocument(doc)
    }

    @discardableResult
    func changeMemberRole(
        spaceId: String,
        actorDeviceId: String,
        targetDeviceId: String,
        newRole: SpaceRole,
        nowMs: Int64
    ) throws -> SpaceDeviceMember {
        lock.lock()
        defer { lock.unlock() }

        guard newRole != .organizer else {
            throw SharedSpaceAccessError.cannotAssignOrganizerRole
        }
        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)
        guard targetDeviceId != doc.space.organizerDeviceId else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        guard let idx = doc.members.firstIndex(where: { $0.deviceId == targetDeviceId }) else {
            throw SharedSpaceAccessError.memberNotFound
        }
        guard doc.members[idx].status == .approved,
              doc.members[idx].accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.notAdmitted
        }
        if doc.members[idx].role == .member && newRole == .viewer {
            try invalidateAccess(&doc, removed: [])
        }
        doc.members[idx].role = newRole
        doc.members[idx].lastSeenAtMs = nowMs
        let updated = doc.members[idx]
        try store.saveSpaceDocument(doc)
        return updated
    }

    func leaveSpace(
        spaceId: String,
        actorDeviceId: String,
        nowMs: Int64
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        guard actorDeviceId != doc.space.organizerDeviceId else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        guard let idx = doc.members.firstIndex(where: { $0.deviceId == actorDeviceId }) else {
            throw SharedSpaceAccessError.memberNotFound
        }
        guard doc.members[idx].status == .approved else { throw SharedSpaceAccessError.notAdmitted }
        doc.members[idx].status = .left
        doc.members[idx].lastSeenAtMs = nowMs
        try invalidateAccess(&doc, removed: [actorDeviceId])
        try store.saveSpaceDocument(doc)
        let owned = Set(doc.items.filter { $0.file?.sourceDeviceId == actorDeviceId }.map(\.itemId))
        let bindings = try store.loadLocalBindings(spaceId: spaceId)
        try store.saveLocalBindings(bindings.filter { !owned.contains($0.itemId) }, spaceId: spaceId)
    }

    @discardableResult
    func setPaused(_ paused: Bool, spaceId: String, actorDeviceId: String, nowMs: Int64) throws -> SharedSpaceDocument {
        lock.lock()
        defer { lock.unlock() }
        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs, allowPaused: true)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)
        let next: SpaceState = paused ? .paused : .active
        guard doc.space.state != next else { return doc }
        if paused {
            for i in doc.invites.indices { doc.invites[i].revoked = true }
            var removed = Set<String>()
            for i in doc.members.indices {
                let member = doc.members[i]
                guard member.status == .pending || (member.status == .approved && member.isTemporaryGuest) else { continue }
                doc.members[i].status = .revoked
                doc.members[i].lastSeenAtMs = nowMs
                removed.insert(member.deviceId)
            }
            try invalidateAccess(&doc, removed: removed)
        }
        doc.space.state = next
        try store.saveSpaceDocument(doc)
        if paused {
            for inv in doc.invites {
                inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: inv.inviteId))
            }
        }
        return doc
    }

    func setManualApproval(_ enabled: Bool, spaceId: String, actorDeviceId: String, nowMs: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs, allowPaused: true)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)
        doc.space.manualApproval = enabled ? true : nil
        try store.saveSpaceDocument(doc)
    }

    @discardableResult
    func saveSpace(
        spaceId: String,
        actorDeviceId: String,
        keepDeviceIds: Set<String>? = nil,
        nowMs: Int64
    ) throws -> SharedSpaceDocument {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs, allowPaused: true)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)

        guard doc.space.mode == .board else { return doc }
        doc.space.mode = .folder
        doc.space.expiresAtMs = nil

        for i in doc.invites.indices {
            doc.invites[i].revoked = true
            inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: doc.invites[i].inviteId))
        }

        var removed: Set<String> = []
        for i in doc.members.indices {
            let member = doc.members[i]
            guard member.deviceId != doc.space.organizerDeviceId,
                  member.status == .approved || member.status == .pending else { continue }
            // nil keeps trusted members. An explicit empty selection retains only the host.
            if member.status == .pending || member.isTemporaryGuest ||
                member.accessGeneration != doc.space.accessGeneration ||
                keepDeviceIds?.contains(member.deviceId) == false {
                doc.members[i].status = .revoked
                doc.members[i].lastSeenAtMs = nowMs
                removed.insert(member.deviceId)
            }
        }
        try invalidateAccess(&doc, removed: removed)
        try store.saveSpaceDocument(doc)
        return doc
    }

    // Invalidate outstanding grants and force replicas to refresh membership.
    // Preserve notes/links, and remove only the departed devices' file publications.
    private func invalidateAccess(_ doc: inout SharedSpaceDocument, removed: Set<String>) throws {
        let previous = doc.space.accessGeneration
        guard previous < UInt64.max, doc.space.catalogRevision < UInt64.max else {
            throw SharedSpaceAccessError.staleAccessGeneration
        }
        doc.space.accessGeneration += 1
        doc.space.catalogRevision += 1
        for i in doc.members.indices {
            let member = doc.members[i]
            if member.accessGeneration == previous && (member.status == .approved || member.status == .pending) {
                doc.members[i].accessGeneration = doc.space.accessGeneration
            }
        }
        for i in doc.items.indices where !doc.items[i].deleted {
            if let file = doc.items[i].file, removed.contains(file.sourceDeviceId) {
                doc.items[i].deleted = true
                doc.items[i].file?.availability = .unpublished
            }
        }
    }

    @discardableResult
    func closeSpaceForAll(
        spaceId: String,
        actorDeviceId: String,
        reason: String? = nil,
        nowMs: Int64
    ) throws -> SpaceClosedTombstone {
        lock.lock()
        defer { lock.unlock() }

        guard let doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        guard doc.space.accessGeneration < UInt64.max else { throw SharedSpaceAccessError.staleAccessGeneration }
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)

        for inv in doc.invites {
            inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: inv.inviteId))
        }
        let tombstone = SpaceClosedTombstone(
            spaceId: spaceId,
            closedAtMs: nowMs,
            accessGeneration: doc.space.accessGeneration + 1,
            reason: reason ?? "Organizer closed space"
        )
        try store.recordTombstone(tombstone)
        try store.deleteSpaceDocument(spaceId: spaceId)
        return tombstone
    }

    func evaluateExpiration(spaceId: String, nowMs: Int64) throws -> SpaceState {
        lock.lock()
        defer { lock.unlock() }

        if try store.isClosedSpace(spaceId: spaceId) {
            return .closed
        }
        guard var doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        if doc.space.state == .closed {
            return .closed
        }
        if doc.space.state == .expired {
            return .expired
        }
        if let exp = doc.space.expiresAtMs, nowMs >= exp {
            doc.space.state = .expired
            try store.saveSpaceDocument(doc)
            return .expired
        }
        return doc.space.state
    }

    func canPerform(
        _ action: SharedSpaceAccessAction,
        actorDeviceId: String,
        targetItemAuthorId: String? = nil,
        spaceId: String,
        nowMs: Int64
    ) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        guard let member = doc.members.first(where: { $0.deviceId == actorDeviceId }),
              member.status == .approved,
              member.accessGeneration == doc.space.accessGeneration else {
            return false
        }

        switch action {
        case .readCatalog, .downloadFile:
            return true
        case .addOwnItem:
            return member.role == .organizer || member.role == .member
        case .editOwnItem, .unpublishOwnItem:
            guard member.role == .organizer || member.role == .member else { return false }
            return targetItemAuthorId == actorDeviceId
        case .unpublishOtherItem, .manageInvites, .changeRoles, .removeMember, .saveSpace, .closeSpace:
            return member.role == .organizer
        case .replaceOtherOriginal:
            // Nobody (not even organizer) can overwrite another participant's original file.
            return targetItemAuthorId == actorDeviceId && member.role != .viewer
        }
    }

    /// The device ID comes from the authenticated transport, never from the operation payload.
    func applyGuestMove(spaceId: String, deviceId: String, operation: SpaceOperation, nowMs: Int64) throws -> String {
        let engine = SharedSpaceSyncEngine(store: store, access: self, limits: limits)
        do {
            switch try engine.applySignedOperation(spaceId: spaceId, operation: operation,
                                                   guestDeviceId: deviceId, nowMs: nowMs) {
            case .applied: return "applied"
            case .duplicate: return "duplicate"
            case .positionConflict: return "conflict"
            default: return "denied"
            }
        } catch is SharedSpaceAccessError, is SharedSpaceCryptoError, is SharedSpaceSyncError,
                is SharedSpaceValidationError, is SpaceCanvasError {
            return "denied"
        }
    }

    enum GuestZoneCommandResult: Equatable, Sendable {
        case applied(revision: UInt64)
        case duplicate(revision: UInt64)
        case conflict(revision: UInt64)
        case denied
    }

    enum OrganizerDragCommitResult: Equatable, Sendable {
        case applied(revision: UInt64)
        case conflict(revision: UInt64)
        case denied
    }

    /// Commits a single signed organizer drag finish (loose card, nested card, or zone)
    /// using the expected version captured at grab time and the expected access generation.
    func applyOrganizerDragCommit(
        spaceId: String,
        organizerIdentity: SharedSpaceDeviceIdentity,
        target: SpaceDrag.Target,
        expectedVersion: String,
        expectedGeneration: UInt64,
        worldOrigin: SpaceCanvasPoint,
        nowMs: Int64
    ) throws -> OrganizerDragCommitResult {
        guard worldOrigin.x.isFinite, worldOrigin.y.isFinite,
              abs(worldOrigin.x) <= 1e7, abs(worldOrigin.y) <= 1e7 else {
            return .denied
        }
        let normalizedOrigin = SpaceCanvasPoint(
            x: worldOrigin.x == 0 ? 0 : worldOrigin.x,
            y: worldOrigin.y == 0 ? 0 : worldOrigin.y
        )
        let doc = try authorizedDocument(
            spaceId: spaceId,
            requesterDeviceId: organizerIdentity.deviceId,
            nowMs: nowMs
        )
        guard doc.space.spaceId == spaceId,
              doc.space.organizerDeviceId == organizerIdentity.deviceId,
              doc.members.contains(where: {
                  $0.deviceId == organizerIdentity.deviceId &&
                      $0.publicKeyB64 == organizerIdentity.publicKeyB64 &&
                      $0.role == .organizer &&
                      $0.status == .approved &&
                      $0.accessGeneration == doc.space.accessGeneration
              }) else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        guard doc.space.accessGeneration == expectedGeneration else {
            return .denied
        }

        let kind: SpaceZoneCommandKind
        switch target {
        case let .zone(zoneId):
            guard SpaceDrag.isValidIdentifier(zoneId),
                  let baseZoneRev = SpaceDrag.parseRevision(expectedVersion, minimum: 1) else {
                return .denied
            }
            kind = .moveZone(zoneId: zoneId, baseZoneRevision: baseZoneRev, worldOrigin: normalizedOrigin)
        case let .card(itemId, parent: nil):
            guard SpaceDrag.isValidIdentifier(itemId),
                  let baseItemRev = SpaceDrag.parseRevision(expectedVersion, minimum: 0) else {
                return .denied
            }
            kind = .moveCanvasItem(
                itemId: itemId,
                baseItemRevision: baseItemRev,
                expectedZoneId: nil,
                baseZoneRevision: nil,
                targetWorldOrigin: normalizedOrigin
            )
        case let .card(itemId, parent: .some(zoneId)):
            let parts = expectedVersion.split(separator: ":", omittingEmptySubsequences: false)
            guard SpaceDrag.isValidIdentifier(itemId),
                  SpaceDrag.isValidIdentifier(zoneId),
                  parts.count == 2,
                  let baseItemRev = SpaceDrag.parseRevision(String(parts[0]), minimum: 0),
                  let baseZoneRev = SpaceDrag.parseRevision(String(parts[1]), minimum: 1) else {
                return .denied
            }
            kind = .moveCanvasItem(
                itemId: itemId,
                baseItemRevision: baseItemRev,
                expectedZoneId: zoneId,
                baseZoneRevision: baseZoneRev,
                targetWorldOrigin: normalizedOrigin
            )
        }

        let command = SpaceZoneCommand(
            opId: "op-\(UUID().uuidString.lowercased())",
            spaceId: spaceId,
            accessGeneration: expectedGeneration,
            createdAtMs: nowMs,
            kind: kind
        )
        let engine = SharedSpaceSyncEngine(store: store, access: self, limits: limits)
        do {
            switch try engine.applyZoneCommand(
                spaceId: spaceId,
                actor: organizerIdentity,
                command: command,
                nowMs: nowMs
            ) {
            case .applied(_, let revision):
                return .applied(revision: revision)
            case .zoneConflict, .positionConflict:
                let currentDoc = try authorizedDocument(
                    spaceId: spaceId,
                    requesterDeviceId: organizerIdentity.deviceId,
                    nowMs: nowMs
                )
                return .conflict(revision: currentDoc.space.catalogRevision)
            default:
                return .denied
            }
        } catch let error as SharedSpaceAccessError {
            switch error {
            case .spaceNotFound, .spacePaused, .spaceExpired, .spaceClosed, .notAdmitted:
                throw error
            default:
                return .denied
            }
        } catch is SharedSpaceCryptoError, is SharedSpaceSyncError,
                is SharedSpaceValidationError, is SpaceCanvasError {
            return .denied
        }
    }

    /// The device ID and public key come from the authenticated transport, never from the payload.
    /// Throws when the channel itself is invalid/revoked/inactive or `op_id` is malformed so the caller closes it.
    func applyGuestZoneCommand(
        spaceId: String,
        organizerDeviceId: String,
        deviceId: String,
        publicKeyB64: String,
        operation: SpaceOperation,
        nowMs: Int64
    ) throws -> GuestZoneCommandResult {
        guard !operation.opId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        try SharedSpaceValidator.validateIdentifier(operation.opId, field: "op_id")

        func verifyActiveChannel() throws -> (SharedSpaceDocument, SpaceDeviceMember) {
            let doc = try authorizedDocument(spaceId: spaceId, requesterDeviceId: deviceId, nowMs: nowMs)
            guard doc.space.spaceId == spaceId,
                  doc.space.organizerDeviceId == organizerDeviceId,
                  deviceId != organizerDeviceId,
                  doc.members.contains(where: {
                      $0.deviceId == organizerDeviceId &&
                          $0.role == .organizer &&
                          $0.status == .approved &&
                          $0.accessGeneration == doc.space.accessGeneration
                  }),
                  let peer = doc.members.first(where: {
                      $0.deviceId == deviceId &&
                          $0.publicKeyB64 == publicKeyB64 &&
                          $0.role != .organizer &&
                          $0.status == .approved &&
                          $0.accessGeneration == doc.space.accessGeneration
                  }) else {
                throw SharedSpaceAccessError.unauthorizedRole
            }
            return (doc, peer)
        }

        let (_, peer) = try verifyActiveChannel()
        guard peer.role == .member else { return .denied }

        let engine = SharedSpaceSyncEngine(store: store, access: self, limits: limits)
        do {
            switch try engine.applyAuthenticatedZoneOperation(
                spaceId: spaceId,
                actorDeviceId: deviceId,
                actorPublicKeyB64: publicKeyB64,
                operation: operation,
                nowMs: nowMs
            ) {
            case .applied(_, let revision):
                return .applied(revision: revision)
            case .duplicate:
                let (doc, _) = try verifyActiveChannel()
                return .duplicate(revision: doc.space.catalogRevision)
            case .zoneConflict, .positionConflict:
                let (doc, _) = try verifyActiveChannel()
                return .conflict(revision: doc.space.catalogRevision)
            default:
                return .denied
            }
        } catch let error as SharedSpaceAccessError {
            switch error {
            case .spaceNotFound, .spacePaused, .spaceExpired, .spaceClosed, .notAdmitted:
                throw error
            case .staleAccessGeneration:
                _ = try verifyActiveChannel()
                return .denied
            default:
                return .denied
            }
        } catch is SharedSpaceCryptoError, is SharedSpaceSyncError,
                is SharedSpaceValidationError, is SpaceCanvasError {
            return .denied
        }
    }

    func authorizedSnapshot(
        spaceId: String,
        requesterDeviceId: String,
        pageIndex: Int = 0,
        nowMs: Int64
    ) throws -> SpaceSnapshotPage {
        let doc = try authorizedDocument(spaceId: spaceId, requesterDeviceId: requesterDeviceId, nowMs: nowMs)
        let pageSize = max(1, limits.snapshotPageSize)
        let totalPages = max(1, (doc.items.count + pageSize - 1) / pageSize)
        let safePage = min(max(0, pageIndex), totalPages - 1)
        let start = safePage * pageSize
        let end = min(doc.items.count, start + pageSize)
        let slice = start < end ? Array(doc.items[start..<end]) : []

        let snapshotSequence = doc.opLog.last?.sequence ?? doc.compactedThroughSequence ?? 0
        return SpaceSnapshotPage(
            protocolVersion: limits.protocolVersion,
            space: doc.space,
            members: doc.members,
            pageIndex: safePage,
            totalPages: totalPages,
            snapshotSequence: snapshotSequence,
            canvas: safePage == 0 ? doc.canvas : nil,
            items: slice
        )
    }

    /// Internal use only. Send the public projection, never the full local document.
    func arrangeCanvas(spaceId: String, identity: SharedSpaceDeviceIdentity, expectedRevision: UInt64,
                       nowMs: Int64) throws -> SharedSpaceCanvasArrangePlan {
        lock.lock()
        defer { lock.unlock() }
        let original = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: original, actorDeviceId: identity.deviceId)
        guard original.space.spaceId == spaceId,
              original.members.first(where: { $0.deviceId == identity.deviceId })?.publicKeyB64 == identity.publicKeyB64
        else { throw SharedSpaceAccessError.unauthorizedRole }
        guard original.space.catalogRevision == expectedRevision else {
            throw SpaceCanvasError.invalidCanvas("stale arrangement")
        }
        let plan = SharedSpaceCanvasCommands.arrangePlan(for: original)
        var updated = try SharedSpaceCanvasCommands.applyingArrange(plan, to: original)
        updated.space.lastSyncedAtMs = nowMs
        try store.saveArrangedDocument(updated, replacing: original)
        return plan
    }

    func authorizedDocument(spaceId: String, requesterDeviceId: String, nowMs: Int64) throws -> SharedSpaceDocument {
        lock.lock()
        defer { lock.unlock() }
        let doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        guard let member = doc.members.first(where: { $0.deviceId == requesterDeviceId }),
              member.status == .approved else {
            throw SharedSpaceAccessError.notAdmitted
        }
        guard member.accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.staleAccessGeneration
        }
        return doc
    }

    static func verifyMemberForWrite(
        doc: SharedSpaceDocument,
        spaceId: String,
        deviceId: String,
        expectedPublicKeyB64: String?,
        opAccessGeneration: UInt64
    ) throws -> SpaceDeviceMember {
        guard doc.space.spaceId == spaceId else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        guard opAccessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.staleAccessGeneration
        }
        guard let member = doc.members.first(where: { $0.deviceId == deviceId && $0.status == .approved }) else {
            throw SharedSpaceAccessError.notAdmitted
        }
        guard member.accessGeneration == doc.space.accessGeneration else {
            throw SharedSpaceAccessError.staleAccessGeneration
        }
        if let expectedPublicKeyB64, member.publicKeyB64 != expectedPublicKeyB64 {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        if member.role == .organizer && doc.space.organizerDeviceId != member.deviceId {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        return member
    }

    static func checkZonePermission(
        actor: SpaceDeviceMember,
        permission: SpaceZonePermission,
        targetZoneAuthorId: String? = nil
    ) throws {
        switch actor.role {
        case .viewer:
            throw SharedSpaceAccessError.unauthorizedRole
        case .organizer:
            return
        case .member:
            switch permission {
            case .createZone, .moveSharedObject:
                return
            case .manageZone:
                guard targetZoneAuthorId == actor.deviceId else {
                    throw SharedSpaceAccessError.unauthorizedRole
                }
            }
        }
    }

    func loadActiveDocumentLocked(spaceId: String, nowMs: Int64, allowPaused: Bool = false) throws -> SharedSpaceDocument {
        if try store.isClosedSpace(spaceId: spaceId) {
            throw SharedSpaceAccessError.spaceClosed
        }
        guard var doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        if doc.space.state == .closed {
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
        if !allowPaused && doc.space.state == .paused {
            throw SharedSpaceAccessError.spacePaused
        }
        return doc
    }

    private func requireOrganizerLocked(doc: SharedSpaceDocument, actorDeviceId: String) throws {
        guard actorDeviceId == doc.space.organizerDeviceId,
              let actor = doc.members.first(where: { $0.deviceId == actorDeviceId }),
              actor.status == .approved,
              actor.accessGeneration == doc.space.accessGeneration,
              actor.role == .organizer else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
    }

    private static func inviteKey(spaceId: String, inviteId: String) -> String {
        "\(spaceId):\(inviteId)"
    }

    private func constantTimeEqualHex(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.lowercased().utf8)
        let bBytes = Array(b.lowercased().utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}
