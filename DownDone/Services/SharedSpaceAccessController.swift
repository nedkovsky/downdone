import Foundation

enum SharedSpaceAccessError: Error, Equatable, Sendable {
    case spaceNotFound
    case spaceExpired
    case spaceClosed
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
    private let lock = NSLock()
    /// In-memory map of `(spaceId, inviteId) -> sha256Hex(secret)` for organizer verification.
    private var inviteSecretHashes: [String: String] = [:]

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

    func registerInviteSecretHash(_ hashHex: String, spaceId: String, inviteId: String) {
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
        if let expectedHash = inviteSecretHashes[Self.inviteKey(spaceId: spaceId, inviteId: inviteId)] {
            guard let provided = providedSecretHashHex, constantTimeEqualHex(expectedHash, provided) else {
                throw SharedSpaceAccessError.invalidInviteSecret
            }
        }

        let activeMembersCount = doc.members.filter { $0.status == .approved || $0.status == .pending }.count
        if !doc.members.contains(where: { $0.deviceId == deviceId }) && activeMembersCount >= limits.maxParticipants {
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
        if let idx = doc.members.firstIndex(where: { $0.deviceId == deviceId }) {
            doc.members[idx] = member
        } else {
            doc.members.append(member)
        }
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
        doc.members[idx].status = .revoked
        doc.members[idx].lastSeenAtMs = nowMs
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
        doc.members[idx].status = .left
        doc.members[idx].lastSeenAtMs = nowMs
        try store.saveSpaceDocument(doc)
        try store.saveLocalBindings([], spaceId: spaceId)
    }

    @discardableResult
    func saveSpace(
        spaceId: String,
        actorDeviceId: String,
        keepDeviceIds: Set<String> = [],
        nowMs: Int64
    ) throws -> SharedSpaceDocument {
        lock.lock()
        defer { lock.unlock() }

        var doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
        try requireOrganizerLocked(doc: doc, actorDeviceId: actorDeviceId)

        let nextGeneration = doc.space.accessGeneration + 1
        doc.space.mode = .folder
        doc.space.expiresAtMs = nil
        doc.space.accessGeneration = nextGeneration

        for i in doc.invites.indices {
            doc.invites[i].revoked = true
            inviteSecretHashes.removeValue(forKey: Self.inviteKey(spaceId: spaceId, inviteId: doc.invites[i].inviteId))
        }

        for i in doc.members.indices {
            let member = doc.members[i]
            if member.deviceId == doc.space.organizerDeviceId {
                doc.members[i].accessGeneration = nextGeneration
                doc.members[i].lastSeenAtMs = nowMs
            } else if member.status == .approved && (!member.isTemporaryGuest || keepDeviceIds.contains(member.deviceId)) {
                doc.members[i].accessGeneration = nextGeneration
                doc.members[i].lastSeenAtMs = nowMs
            } else if member.status == .approved || member.status == .pending {
                doc.members[i].status = .revoked
                doc.members[i].lastSeenAtMs = nowMs
            }
        }

        try store.saveSpaceDocument(doc)
        return doc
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

        let doc = try loadActiveDocumentLocked(spaceId: spaceId, nowMs: nowMs)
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
        return .active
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

    func authorizedSnapshot(
        spaceId: String,
        requesterDeviceId: String,
        pageIndex: Int = 0,
        nowMs: Int64
    ) throws -> SpaceSnapshotPage {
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

        let pageSize = max(1, limits.snapshotPageSize)
        let totalPages = max(1, (doc.items.count + pageSize - 1) / pageSize)
        let safePage = min(max(0, pageIndex), totalPages - 1)
        let start = safePage * pageSize
        let end = min(doc.items.count, start + pageSize)
        let slice = start < end ? Array(doc.items[start..<end]) : []

        return SpaceSnapshotPage(
            protocolVersion: limits.protocolVersion,
            space: doc.space,
            members: doc.members,
            pageIndex: safePage,
            totalPages: totalPages,
            items: slice
        )
    }

    private func loadActiveDocumentLocked(spaceId: String, nowMs: Int64) throws -> SharedSpaceDocument {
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
        return doc
    }

    private func requireOrganizerLocked(doc: SharedSpaceDocument, actorDeviceId: String) throws {
        guard actorDeviceId == doc.space.organizerDeviceId,
              let actor = doc.members.first(where: { $0.deviceId == actorDeviceId }),
              actor.status == .approved,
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
