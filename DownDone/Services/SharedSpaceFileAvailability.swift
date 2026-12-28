import CryptoKit
import Darwin
import Foundation

enum SpaceFileVerificationState: String, Codable, Equatable, Sendable {
    case notApplicable = "not_applicable"
    case pending
    case verified
    case failed
}

enum SpaceFileAvailabilityReason: String, Codable, Equatable, Sendable {
    case notFileItem = "not_file_item"
    case spaceClosed = "space_closed"
    case spaceExpired = "space_expired"
    case spacePaused = "space_paused"
    case requesterAccessDenied = "requester_access_denied"
    case itemDeleted = "item_deleted"
    case missingFileMetadata = "missing_file_metadata"
    case unpublished
    case ownerAccessDenied = "owner_access_denied"
    case storedUnavailable = "stored_unavailable"
    case organizerOffline = "organizer_offline"
    case ownerOffline = "owner_offline"
    case verificationPending = "verification_pending"
    case verificationFailed = "verification_failed"
    case available
}

struct SpaceFileAvailabilityResolution: Codable, Equatable, Sendable {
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

struct SpaceOwnerConnectionSession: Codable, Equatable, Sendable {
    let ownerDeviceId: String
    let connectionId: String
    let accessGeneration: UInt64
    let connectedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case ownerDeviceId = "owner_device_id"
        case connectionId = "connection_id"
        case accessGeneration = "access_generation"
        case connectedAtMs = "connected_at_ms"
    }
}

/// Privacy-safe verification result exchanged in-memory (and prepared for S4.2 wire delivery).
/// Contains NO local path, volume identifier, volume name, or security-scoped bookmark.
struct SpaceFileVerificationReport: Codable, Equatable, Sendable {
    let spaceId: String
    let itemId: String
    let ownerDeviceId: String
    let contentVersion: String
    let connectionId: String
    let accessGeneration: UInt64
    let checkSequence: UInt64
    let health: SharedSpaceBindingHealth
    let checkedAtMs: Int64
    let bindingFingerprint: String?

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case itemId = "item_id"
        case ownerDeviceId = "owner_device_id"
        case contentVersion = "content_version"
        case connectionId = "connection_id"
        case accessGeneration = "access_generation"
        case checkSequence = "check_sequence"
        case health
        case checkedAtMs = "checked_at_ms"
        case bindingFingerprint = "binding_fingerprint"
    }
}

enum SpaceVerificationRejectionReason: String, Codable, Equatable, Sendable {
    case spaceInactive = "space_inactive"
    case spaceMismatch = "space_mismatch"
    case itemNotFound = "item_not_found"
    case notFileItem = "not_file_item"
    case itemDeleted = "item_deleted"
    case missingFileMetadata = "missing_file_metadata"
    case unpublished
    case senderNotOwner = "sender_not_owner"
    case ownerMismatch = "owner_mismatch"
    case ownerNotAuthorized = "owner_not_authorized"
    case staleAccessGeneration = "stale_access_generation"
    case staleConnection = "stale_connection"
    case versionMismatch = "version_mismatch"
    case bindingMismatch = "binding_mismatch"
    case staleSequence = "stale_sequence"
}

enum SpaceVerificationApplyOutcome: Equatable, Sendable {
    case accepted(SpaceFileVerificationReport)
    case rejected(SpaceVerificationRejectionReason)
}

/// Immutable O(1)-lookup catalog index built once from a single `SharedSpaceDocument` load.
/// Allows disconnect/reconnect/evaluation across 10,000+ cards with zero extra document reads.
final class SpaceFileCatalogIndex: @unchecked Sendable {
    let space: SharedSpace
    let spaceClosed: Bool
    let membersById: [String: SpaceDeviceMember]
    let itemsById: [String: SpaceItem]
    let fileItemIdsByOwner: [String: [String]]
    let fileItemIds: [String]
    let nonFileItemCount: Int

    init(document: SharedSpaceDocument, spaceClosed: Bool = false) {
        self.space = document.space
        self.spaceClosed = spaceClosed

        var members: [String: SpaceDeviceMember] = [:]
        members.reserveCapacity(document.members.count)
        for member in document.members {
            members[member.deviceId] = member
        }
        self.membersById = members

        var items: [String: SpaceItem] = [:]
        items.reserveCapacity(document.items.count)
        var byOwner: [String: [String]] = [:]
        var files: [String] = []
        var nonFiles = 0

        for item in document.items {
            items[item.itemId] = item
            if item.kind == .file {
                files.append(item.itemId)
                if let ownerId = item.file?.sourceDeviceId, !ownerId.isEmpty {
                    byOwner[ownerId, default: []].append(item.itemId)
                }
            } else {
                nonFiles += 1
            }
        }
        self.itemsById = items
        self.fileItemIdsByOwner = byOwner
        self.fileItemIds = files
        self.nonFileItemCount = nonFiles
    }
}

/// In-memory session availability state for one space.
/// Never writes to `SharedSpaceDocument`, revisions, or the op log.
final class SharedSpaceFileAvailabilityTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var organizerOnlineFlag: Bool
    private var activeOwnerSessions: [String: SpaceOwnerConnectionSession] = [:]
    private var retiredConnectionIds: Set<String> = []
    private var reportsByItemId: [String: SpaceFileVerificationReport] = [:]
    private var sequencesByOwner: [String: [String: UInt64]] = [:]

    init(organizerOnline: Bool = false) {
        self.organizerOnlineFlag = organizerOnline
    }

    var isOrganizerOnline: Bool {
        lock.withLock { organizerOnlineFlag }
    }

    func setOrganizerOnline(_ online: Bool) {
        lock.withLock {
            organizerOnlineFlag = online
        }
    }

    /// Registers a new authenticated connection session for an owner.
    /// Rejects empty identifiers or reused retired `connectionId` values.
    /// Retires any previous active connection for the same owner and clears all their
    /// cached verification results so every file enters `.pending` until re-verified.
    @discardableResult
    func markOwnerConnected(
        ownerDeviceId: String,
        connectionId: String,
        accessGeneration: UInt64,
        nowMs: Int64
    ) -> Bool {
        guard !ownerDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !connectionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return lock.withLock {
            if retiredConnectionIds.contains(connectionId) {
                return false
            }
            if let existing = activeOwnerSessions[ownerDeviceId] {
                if existing.connectionId == connectionId {
                    return false
                }
                retiredConnectionIds.insert(existing.connectionId)
            }
            clearOwnerReportsLocked(ownerDeviceId: ownerDeviceId)
            activeOwnerSessions[ownerDeviceId] = SpaceOwnerConnectionSession(
                ownerDeviceId: ownerDeviceId,
                connectionId: connectionId,
                accessGeneration: accessGeneration,
                connectedAtMs: nowMs
            )
            return true
        }
    }

    /// Marks an owner disconnected and clears all cached verification results for their files.
    /// If `connectionId` is provided and does not match the active session, the stale
    /// disconnect is ignored and returns `false`.
    @discardableResult
    func markOwnerDisconnected(
        ownerDeviceId: String,
        connectionId: String? = nil
    ) -> Bool {
        lock.withLock {
            guard let existing = activeOwnerSessions[ownerDeviceId] else {
                return false
            }
            if let connectionId, existing.connectionId != connectionId {
                return false
            }
            activeOwnerSessions.removeValue(forKey: ownerDeviceId)
            retiredConnectionIds.insert(existing.connectionId)
            clearOwnerReportsLocked(ownerDeviceId: ownerDeviceId)
            return true
        }
    }

    func invalidateBinding(ownerDeviceId: String, itemId: String, minNextSequence: UInt64? = nil) {
        lock.withLock {
            // Keep the sequence floor until this connection retires.
            if reportsByItemId[itemId]?.ownerDeviceId == ownerDeviceId {
                reportsByItemId.removeValue(forKey: itemId)
            }
            if let minNext = minNextSequence, minNext > 1 {
                let floor = minNext - 1
                let existing = sequencesByOwner[ownerDeviceId]?[itemId] ?? 0
                if floor > existing {
                    sequencesByOwner[ownerDeviceId, default: [:]][itemId] = floor
                }
            }
        }
    }

    func activeOwnerSession(for ownerDeviceId: String) -> SpaceOwnerConnectionSession? {
        lock.withLock {
            activeOwnerSessions[ownerDeviceId]
        }
    }

    /// Records a verification report only if it matches the authenticated sender, authoritative
    /// catalog membership/ownership, active owner connection, access generation, content version,
    /// optional binding fingerprint, and a strictly increasing `checkSequence`.
    @discardableResult
    func recordVerificationResult(
        _ report: SpaceFileVerificationReport,
        authenticatedSenderDeviceId: String,
        in index: SpaceFileCatalogIndex,
        expectedBindingId: String? = nil,
        nowMs: Int64
    ) -> SpaceVerificationApplyOutcome {
        if index.spaceClosed || Self.isSpaceInactive(index.space, nowMs: nowMs) != nil {
            return .rejected(.spaceInactive)
        }
        guard report.spaceId == index.space.spaceId else {
            return .rejected(.spaceMismatch)
        }
        guard let item = index.itemsById[report.itemId] else {
            return .rejected(.itemNotFound)
        }
        guard item.kind == .file else {
            return .rejected(.notFileItem)
        }
        guard !item.deleted, item.spaceId == index.space.spaceId else {
            return .rejected(.itemDeleted)
        }
        guard let file = item.file,
              !file.sourceDeviceId.isEmpty,
              !file.contentVersion.isEmpty else {
            return .rejected(.missingFileMetadata)
        }
        guard file.availability != .unpublished else {
            return .rejected(.unpublished)
        }
        guard authenticatedSenderDeviceId == file.sourceDeviceId else {
            return .rejected(.senderNotOwner)
        }
        guard report.ownerDeviceId == file.sourceDeviceId,
              item.authorDeviceId == file.sourceDeviceId else {
            return .rejected(.ownerMismatch)
        }
        guard report.accessGeneration == index.space.accessGeneration else {
            return .rejected(.staleAccessGeneration)
        }
        guard Self.isMemberAuthorized(
            deviceId: file.sourceDeviceId,
            membersById: index.membersById,
            space: index.space
        ) else {
            return .rejected(.ownerNotAuthorized)
        }
        guard report.contentVersion == file.contentVersion else {
            return .rejected(.versionMismatch)
        }
        if let expectedBindingId {
            guard report.bindingFingerprint == expectedBindingId else {
                return .rejected(.bindingMismatch)
            }
        }

        return lock.withLock {
            guard let session = activeOwnerSessions[file.sourceDeviceId],
                  session.connectionId == report.connectionId,
                  session.accessGeneration == index.space.accessGeneration else {
                return .rejected(.staleConnection)
            }
            if let last = sequencesByOwner[file.sourceDeviceId]?[report.itemId], report.checkSequence <= last {
                return .rejected(.staleSequence)
            }
            sequencesByOwner[file.sourceDeviceId, default: [:]][report.itemId] = report.checkSequence
            reportsByItemId[report.itemId] = report
            return .accepted(report)
        }
    }

    @discardableResult
    func recordVerificationResult(
        _ report: SpaceFileVerificationReport,
        authenticatedSenderDeviceId: String,
        in document: SharedSpaceDocument,
        spaceClosed: Bool = false,
        expectedBindingId: String? = nil,
        nowMs: Int64
    ) -> SpaceVerificationApplyOutcome {
        let index = SpaceFileCatalogIndex(document: document, spaceClosed: spaceClosed)
        return recordVerificationResult(
            report,
            authenticatedSenderDeviceId: authenticatedSenderDeviceId,
            in: index,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    /// Evaluates effective availability using the exact 15-level priority table.
    func evaluate(
        itemId: String,
        in index: SpaceFileCatalogIndex,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        nowMs: Int64
    ) -> SpaceFileAvailabilityResolution {
        guard let item = index.itemsById[itemId] else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .unpublished,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .itemDeleted,
                canRequestDownload: false
            )
        }
        return evaluateIndexedItem(
            item,
            space: index.space,
            membersById: index.membersById,
            spaceClosed: index.spaceClosed,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    func evaluate(
        item: SpaceItem,
        in document: SharedSpaceDocument,
        requesterDeviceId: String,
        spaceClosed: Bool = false,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        nowMs: Int64
    ) -> SpaceFileAvailabilityResolution {
        evaluate(
            itemId: item.itemId,
            in: SpaceFileCatalogIndex(document: document, spaceClosed: spaceClosed),
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    func evaluateAllFiles(
        in index: SpaceFileCatalogIndex,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingIdByItemId: [String: String]? = nil,
        nowMs: Int64
    ) -> [String: SpaceFileAvailabilityResolution] {
        return lock.withLock {
            let orgOnline = organizerOnlineFlag && organizerOnline != false
            var out: [String: SpaceFileAvailabilityResolution] = [:]
            out.reserveCapacity(index.fileItemIds.count)
            for itemId in index.fileItemIds {
                guard let item = index.itemsById[itemId] else { continue }
                out[itemId] = evaluateLocked(
                    item: item,
                    space: index.space,
                    membersById: index.membersById,
                    spaceClosed: index.spaceClosed,
                    requesterDeviceId: requesterDeviceId,
                    organizerOnline: orgOnline,
                    expectedBindingId: expectedBindingIdByItemId?[itemId],
                    nowMs: nowMs
                )
            }
            return out
        }
    }

    func evaluateOwnedFiles(
        ownerDeviceId: String,
        in index: SpaceFileCatalogIndex,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingIdByItemId: [String: String]? = nil,
        nowMs: Int64
    ) -> [String: SpaceFileAvailabilityResolution] {
        guard let itemIds = index.fileItemIdsByOwner[ownerDeviceId] else {
            return [:]
        }
        return lock.withLock {
            let orgOnline = organizerOnlineFlag && organizerOnline != false
            var out: [String: SpaceFileAvailabilityResolution] = [:]
            out.reserveCapacity(itemIds.count)
            for itemId in itemIds {
                guard let item = index.itemsById[itemId] else { continue }
                out[itemId] = evaluateLocked(
                    item: item,
                    space: index.space,
                    membersById: index.membersById,
                    spaceClosed: index.spaceClosed,
                    requesterDeviceId: requesterDeviceId,
                    organizerOnline: orgOnline,
                    expectedBindingId: expectedBindingIdByItemId?[itemId],
                    nowMs: nowMs
                )
            }
            return out
        }
    }

    private func evaluateIndexedItem(
        _ item: SpaceItem,
        space: SharedSpace,
        membersById: [String: SpaceDeviceMember],
        spaceClosed: Bool,
        requesterDeviceId: String,
        organizerOnline: Bool?,
        expectedBindingId: String?,
        nowMs: Int64
    ) -> SpaceFileAvailabilityResolution {
        lock.withLock {
            evaluateLocked(
                item: item,
                space: space,
                membersById: membersById,
                spaceClosed: spaceClosed,
                requesterDeviceId: requesterDeviceId,
                organizerOnline: organizerOnlineFlag && organizerOnline != false,
                expectedBindingId: expectedBindingId,
                nowMs: nowMs
            )
        }
    }

    private func evaluateLocked(
        item: SpaceItem,
        space: SharedSpace,
        membersById: [String: SpaceDeviceMember],
        spaceClosed: Bool,
        requesterDeviceId: String,
        organizerOnline: Bool,
        expectedBindingId: String?,
        nowMs: Int64
    ) -> SpaceFileAvailabilityResolution {
        // Priority 1: Non-file items are untouched by file availability rules.
        if item.kind != .file {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: nil,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .notFileItem,
                canRequestDownload: false
            )
        }
        // Priority 2: Space closed.
        if spaceClosed || space.state == .closed {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .spaceClosed,
                canRequestDownload: false
            )
        }
        // Priority 3: Space expired.
        if space.state == .expired || (space.expiresAtMs.map { nowMs >= $0 } ?? false) {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .spaceExpired,
                canRequestDownload: false
            )
        }
        // Priority 4: Space paused.
        if space.state == .paused {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .spacePaused,
                canRequestDownload: false
            )
        }
        // Priority 5: Requester access denied (never masked by offline).
        if !Self.isMemberAuthorized(
            deviceId: requesterDeviceId,
            membersById: membersById,
            space: space
        ) {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .requesterAccessDenied,
                canRequestDownload: false
            )
        }
        // Priority 6: Deleted or cross-space item.
        if item.deleted || item.spaceId != space.spaceId {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .unpublished,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .itemDeleted,
                canRequestDownload: false
            )
        }
        // Priority 7: Missing/invalid file metadata.
        guard let file = item.file,
              !file.sourceDeviceId.isEmpty,
              !file.contentVersion.isEmpty else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .unpublished,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .missingFileMetadata,
                canRequestDownload: false
            )
        }
        // Priority 8: Stored publication unpublished (never masked by offline).
        if file.availability == .unpublished {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .unpublished,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .unpublished,
                canRequestDownload: false
            )
        }
        // Priority 9: Owner access denied or author/source mismatch (never masked by offline).
        if file.sourceDeviceId != item.authorDeviceId
            || !Self.isMemberAuthorized(
                deviceId: file.sourceDeviceId,
                membersById: membersById,
                space: space
            ) {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .ownerAccessDenied,
                canRequestDownload: false
            )
        }
        // Priority 10: Stored publication unavailable.
        if file.availability != .available {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: file.availability,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .storedUnavailable,
                canRequestDownload: false
            )
        }
        // Priority 11: Organizer offline.
        if !organizerOnline {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .organizerOffline,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .organizerOffline,
                canRequestDownload: false
            )
        }
        // Priority 12: Owner offline (or active session from stale generation).
        guard let session = activeOwnerSessions[file.sourceDeviceId],
              session.accessGeneration == space.accessGeneration else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .ownerOffline,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .ownerOffline,
                canRequestDownload: false
            )
        }
        // Priority 13: Verification pending (no matching report for this session/version/binding).
        guard let report = reportsByItemId[item.itemId],
              report.spaceId == space.spaceId,
              report.itemId == item.itemId,
              report.ownerDeviceId == file.sourceDeviceId,
              report.contentVersion == file.contentVersion,
              report.connectionId == session.connectionId,
              report.accessGeneration == space.accessGeneration,
              expectedBindingId == nil || report.bindingFingerprint == expectedBindingId else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .ownerOffline,
                verificationState: .pending,
                failedHealth: nil,
                reason: .verificationPending,
                canRequestDownload: false
            )
        }
        // Priority 14: Verification failed.
        if report.health != .available {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: report.health.asFileAvailability,
                verificationState: .failed,
                failedHealth: report.health,
                reason: .verificationFailed,
                canRequestDownload: false
            )
        }
        // Priority 15: Verified available.
        return SpaceFileAvailabilityResolution(
            effectiveAvailability: .available,
            verificationState: .verified,
            failedHealth: nil,
            reason: .available,
            canRequestDownload: true
        )
    }

    private func clearOwnerReportsLocked(ownerDeviceId: String) {
        guard let sequences = sequencesByOwner.removeValue(forKey: ownerDeviceId) else {
            return
        }
        for itemId in sequences.keys where reportsByItemId[itemId]?.ownerDeviceId == ownerDeviceId {
            reportsByItemId.removeValue(forKey: itemId)
        }
    }

    private static func isSpaceInactive(_ space: SharedSpace, nowMs: Int64) -> SpaceFileAvailabilityReason? {
        if space.state == .closed { return .spaceClosed }
        if space.state == .expired || (space.expiresAtMs.map { nowMs >= $0 } ?? false) { return .spaceExpired }
        if space.state == .paused { return .spacePaused }
        return nil
    }

    private static func isMemberAuthorized(
        deviceId: String,
        membersById: [String: SpaceDeviceMember],
        space: SharedSpace
    ) -> Bool {
        guard let member = membersById[deviceId],
              member.status == .approved,
              member.accessGeneration == space.accessGeneration else {
            return false
        }
        if member.role == .organizer && member.deviceId != space.organizerDeviceId {
            return false
        }
        return true
    }
}

extension SpaceLocalFileBinding {
    /// Deterministic privacy-safe fingerprint used to detect binding changes without leaking local paths.
    var bindingFingerprint: String {
        let canonical = "dd-binding-v1|\(spaceId)|\(itemId)|\(volumeIdentifier)|\(localPath)|\(expectedSizeBytes)|\(expectedModifiedAtMs)|\(verifiedContentVersion)|\(verifiedSha256Hex?.lowercased() ?? "")"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return P2PCrypto.bytesToHex(Data(digest))
    }
}

enum SpaceFileSourceError: Error, Equatable, Sendable {
    case notFound
    case permissionDenied
    case notRegularFile
    case ioError(String)
}

struct SpaceFileIdentity: Equatable, Sendable {
    let deviceId: UInt64
    let inode: UInt64
}

struct SpaceFileStat: Equatable, Sendable {
    let isRegularFile: Bool
    let sizeBytes: UInt64
    let modifiedAtMs: Int64
    let identity: SpaceFileIdentity?
}

protocol SpaceFileReadStream {
    func statHandle() throws -> SpaceFileStat
    func readChunk(maxBytes: Int) throws -> Data
    func close()
}

protocol SpaceLocalFileSource: Sendable {
    func volumeMountExists(forLocalPath path: String) -> Bool
    func stat(path: String) throws -> SpaceFileStat
    func openForReading(path: String) throws -> any SpaceFileReadStream
}

struct SystemSpaceLocalFileSource: SpaceLocalFileSource {
    private final class PosixReadStream: SpaceFileReadStream {
        private var fd: Int32

        init(fd: Int32) {
            self.fd = fd
        }

        deinit {
            close()
        }

        func statHandle() throws -> SpaceFileStat {
            guard fd >= 0 else {
                throw SpaceFileSourceError.ioError("stream_closed")
            }
            var st = Darwin.stat()
            guard Darwin.fstat(fd, &st) == 0 else {
                throw SystemSpaceLocalFileSource.mapErrno(errno)
            }
            return SystemSpaceLocalFileSource.makeFileStat(st)
        }

        func readChunk(maxBytes: Int) throws -> Data {
            guard fd >= 0 else {
                throw SpaceFileSourceError.ioError("stream_closed")
            }
            guard maxBytes > 0 else {
                return Data()
            }
            var buffer = [UInt8](repeating: 0, count: maxBytes)
            while true {
                let n = buffer.withUnsafeMutableBytes { raw -> Int in
                    Darwin.read(fd, raw.baseAddress, maxBytes)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SystemSpaceLocalFileSource.mapErrno(errno)
                }
                if n == 0 {
                    return Data()
                }
                return Data(buffer[0..<n])
            }
        }

        func close() {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
    }

    func volumeMountExists(forLocalPath path: String) -> Bool {
        if path.hasPrefix("/Volumes/") {
            let comps = path.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count >= 2 {
                let mountPath = "/Volumes/\(comps[1])"
                return FileManager.default.fileExists(atPath: mountPath)
            }
        }
        return true
    }

    func stat(path: String) throws -> SpaceFileStat {
        var st = Darwin.stat()
        guard path.withCString({ Darwin.fstatat(AT_FDCWD, $0, &st, 0) }) == 0 else {
            throw Self.mapErrno(errno)
        }
        return Self.makeFileStat(st)
    }

    func openForReading(path: String) throws -> any SpaceFileReadStream {
        let fd = path.withCString { Darwin.open($0, O_RDONLY) }
        guard fd >= 0 else {
            throw Self.mapErrno(errno)
        }
        return PosixReadStream(fd: fd)
    }

    private static func makeFileStat(_ st: Darwin.stat) -> SpaceFileStat {
        let isReg = (st.st_mode & S_IFMT) == S_IFREG
        let size = st.st_size >= 0 ? UInt64(st.st_size) : 0
        let modSeconds = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let modMs = Int64(modSeconds * 1000.0)
        let identity = SpaceFileIdentity(deviceId: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
        return SpaceFileStat(
            isRegularFile: isReg,
            sizeBytes: size,
            modifiedAtMs: modMs,
            identity: identity
        )
    }

    private static func mapErrno(_ code: Int32) -> SpaceFileSourceError {
        switch code {
        case ENOENT, ENOTDIR:
            return .notFound
        case EACCES, EPERM:
            return .permissionDenied
        case EISDIR:
            return .notRegularFile
        default:
            return .ioError(String(cString: strerror(code)))
        }
    }
}

struct SpaceOwnerOriginalVerificationDetail: Equatable, Sendable {
    let health: SharedSpaceBindingHealth
    let verifiedSha256: String?
    let modifiedDuringCheck: Bool
    let failureDetail: String?
}

enum SpaceOwnerOriginalCheckOutcome: Equatable, Sendable {
    case checked(report: SpaceFileVerificationReport, detail: SpaceOwnerOriginalVerificationDetail)
    case foreignOwnerNotInspected
    case invalidItem(SpaceVerificationRejectionReason)
}

enum SharedSpaceOriginalVerifier {
    static let hashChunkSize = 262_144

    /// Strictly inspects an owner's local binding without loading the whole file into memory.
    /// Fails closed on ANY stat, open, or read error — never returns `.available` on read failure.
    static func inspectBinding(
        _ binding: SpaceLocalFileBinding,
        expectedSpaceId: String? = nil,
        expectedItemId: String? = nil,
        expectedContentVersion: String? = nil,
        expectedSizeBytes: UInt64? = nil,
        metadataSha256Hex: String? = nil,
        currentVolumeId: String? = nil,
        fileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    ) -> SpaceOwnerOriginalVerificationDetail {
        if let expectedSpaceId, binding.spaceId != expectedSpaceId {
            return failed(.versionChanged, "space_id_mismatch")
        }
        if let expectedItemId, binding.itemId != expectedItemId {
            return failed(.versionChanged, "item_id_mismatch")
        }
        if let expectedContentVersion, binding.verifiedContentVersion != expectedContentVersion {
            return failed(.versionChanged, "content_version_mismatch")
        }
        if let expectedSizeBytes, binding.expectedSizeBytes != expectedSizeBytes {
            return failed(.versionChanged, "expected_size_mismatch")
        }

        let normalizedMetaSha: String?
        if let raw = metadataSha256Hex {
            guard isValidSha256Hex(raw) else {
                return failed(.versionChanged, "invalid_metadata_sha256")
            }
            normalizedMetaSha = raw.lowercased()
        } else {
            normalizedMetaSha = nil
        }

        let normalizedBindingSha: String?
        if let raw = binding.verifiedSha256Hex {
            guard isValidSha256Hex(raw) else {
                return failed(.versionChanged, "invalid_binding_sha256")
            }
            normalizedBindingSha = raw.lowercased()
        } else {
            normalizedBindingSha = nil
        }

        if let metaSha = normalizedMetaSha, let bindSha = normalizedBindingSha, metaSha != bindSha {
            return failed(.versionChanged, "metadata_binding_sha_mismatch")
        }
        let expectedSha = normalizedMetaSha ?? normalizedBindingSha

        if binding.volumeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return failed(.volumeDisconnected, "missing_volume_identifier")
        }
        if let currentVolumeId, currentVolumeId != binding.volumeIdentifier {
            return failed(.volumeDisconnected, "volume_identifier_mismatch")
        }
        if !fileSource.volumeMountExists(forLocalPath: binding.localPath) {
            return failed(.volumeDisconnected, "volume_unmounted")
        }

        let stat1: SpaceFileStat
        do {
            stat1 = try fileSource.stat(path: binding.localPath)
        } catch let err as SpaceFileSourceError {
            return mapSourceError(err)
        } catch {
            return failed(.accessDenied, "stat_failed")
        }

        guard stat1.isRegularFile else {
            return failed(.versionChanged, "not_regular_file")
        }
        guard stat1.sizeBytes == binding.expectedSizeBytes,
              stat1.modifiedAtMs == binding.expectedModifiedAtMs else {
            return failed(.versionChanged, "metadata_drift")
        }

        let stream: any SpaceFileReadStream
        do {
            stream = try fileSource.openForReading(path: binding.localPath)
        } catch let err as SpaceFileSourceError {
            return mapSourceError(err)
        } catch {
            return failed(.accessDenied, "open_failed")
        }
        defer { stream.close() }

        let fdStat1: SpaceFileStat
        do {
            fdStat1 = try stream.statHandle()
        } catch let err as SpaceFileSourceError {
            return mapSourceError(err)
        } catch {
            return failed(.accessDenied, "fstat_failed")
        }

        guard fdStat1.isRegularFile else {
            return failed(.versionChanged, "not_regular_file")
        }
        if let id1 = stat1.identity, let fdId1 = fdStat1.identity, id1 != fdId1 {
            return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
        }
        guard fdStat1.sizeBytes == binding.expectedSizeBytes,
              fdStat1.modifiedAtMs == binding.expectedModifiedAtMs else {
            return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
        }

        var computedSha: String? = nil
        if let expectedSha {
            var hasher = SHA256()
            var totalRead: UInt64 = 0
            while true {
                let chunk: Data
                do {
                    chunk = try stream.readChunk(maxBytes: hashChunkSize)
                } catch let err as SpaceFileSourceError {
                    return mapSourceError(err)
                } catch {
                    return failed(.accessDenied, "read_failed")
                }
                if chunk.isEmpty { break }
                let (nextTotal, overflow) = totalRead.addingReportingOverflow(UInt64(chunk.count))
                if overflow || nextTotal > binding.expectedSizeBytes {
                    return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
                }
                totalRead = nextTotal
                hasher.update(data: chunk)
            }
            guard totalRead == binding.expectedSizeBytes else {
                return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
            }
            let actualSha = P2PCrypto.bytesToHex(Data(hasher.finalize())).lowercased()
            guard actualSha == expectedSha else {
                return failed(.versionChanged, "sha256_mismatch")
            }
            computedSha = actualSha
        } else {
            // Without a reference SHA-256, verify actual readability without loading the whole file.
            let probe: Data
            do {
                probe = try stream.readChunk(maxBytes: 1)
            } catch let err as SpaceFileSourceError {
                return mapSourceError(err)
            } catch {
                return failed(.accessDenied, "read_failed")
            }
            if binding.expectedSizeBytes > 0 && probe.isEmpty {
                return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
            }
            if binding.expectedSizeBytes == 0 && !probe.isEmpty {
                return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
            }
        }

        let stat2: SpaceFileStat
        let fdStat2: SpaceFileStat
        do {
            stat2 = try fileSource.stat(path: binding.localPath)
            fdStat2 = try stream.statHandle()
        } catch let err as SpaceFileSourceError {
            return mapSourceError(err)
        } catch {
            return failed(.accessDenied, "post_stat_failed")
        }

        guard stat2.isRegularFile,
              fdStat2.isRegularFile,
              stat2.sizeBytes == binding.expectedSizeBytes,
              fdStat2.sizeBytes == binding.expectedSizeBytes,
              stat2.modifiedAtMs == binding.expectedModifiedAtMs,
              fdStat2.modifiedAtMs == binding.expectedModifiedAtMs else {
            return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
        }
        if let id1 = stat1.identity {
            if let id2 = stat2.identity, id2 != id1 {
                return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
            }
            if let fdId2 = fdStat2.identity, fdId2 != id1 {
                return failed(.versionChanged, "modified_during_check", modifiedDuringCheck: true)
            }
        }

        return SpaceOwnerOriginalVerificationDetail(
            health: .available,
            verifiedSha256: computedSha,
            modifiedDuringCheck: false,
            failureDetail: nil
        )
    }

    /// Inspects a file ONLY when `localDeviceId` is its authoritative owner.
    /// A host without the original returns `.foreignOwnerNotInspected` without touching the filesystem.
    static func verifyOwnedOriginal(
        spaceId: String,
        item: SpaceItem,
        localDeviceId: String,
        binding: SpaceLocalFileBinding,
        connectionId: String,
        accessGeneration: UInt64,
        checkSequence: UInt64,
        currentVolumeId: String? = nil,
        nowMs: Int64,
        fileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    ) -> SpaceOwnerOriginalCheckOutcome {
        guard item.kind == .file else {
            return .invalidItem(.notFileItem)
        }
        guard !item.deleted else {
            return .invalidItem(.itemDeleted)
        }
        guard let file = item.file,
              !file.sourceDeviceId.isEmpty,
              !file.contentVersion.isEmpty else {
            return .invalidItem(.missingFileMetadata)
        }
        guard file.availability != .unpublished else {
            return .invalidItem(.unpublished)
        }
        guard file.sourceDeviceId == localDeviceId,
              item.authorDeviceId == localDeviceId else {
            return .foreignOwnerNotInspected
        }
        guard item.spaceId == spaceId else {
            return .invalidItem(.spaceMismatch)
        }

        let detail = inspectBinding(
            binding,
            expectedSpaceId: spaceId,
            expectedItemId: item.itemId,
            expectedContentVersion: file.contentVersion,
            expectedSizeBytes: file.sizeBytes,
            metadataSha256Hex: file.sha256Hex,
            currentVolumeId: currentVolumeId,
            fileSource: fileSource
        )
        let report = SpaceFileVerificationReport(
            spaceId: spaceId,
            itemId: item.itemId,
            ownerDeviceId: localDeviceId,
            contentVersion: file.contentVersion,
            connectionId: connectionId,
            accessGeneration: accessGeneration,
            checkSequence: checkSequence,
            health: detail.health,
            checkedAtMs: nowMs,
            bindingFingerprint: binding.bindingFingerprint
        )
        return .checked(report: report, detail: detail)
    }

    static func verifyOwnedOriginalAsync(
        spaceId: String,
        item: SpaceItem,
        localDeviceId: String,
        binding: SpaceLocalFileBinding,
        connectionId: String,
        accessGeneration: UInt64,
        checkSequence: UInt64,
        currentVolumeId: String? = nil,
        nowMs: Int64,
        fileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    ) async -> SpaceOwnerOriginalCheckOutcome {
        await Task.detached(priority: .utility) {
            verifyOwnedOriginal(
                spaceId: spaceId,
                item: item,
                localDeviceId: localDeviceId,
                binding: binding,
                connectionId: connectionId,
                accessGeneration: accessGeneration,
                checkSequence: checkSequence,
                currentVolumeId: currentVolumeId,
                nowMs: nowMs,
                fileSource: fileSource
            )
        }.value
    }

    private static func isValidSha256Hex(_ raw: String) -> Bool {
        raw.utf8.count == 64 && raw.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func mapSourceError(_ error: SpaceFileSourceError) -> SpaceOwnerOriginalVerificationDetail {
        switch error {
        case .notFound:
            return failed(.fileMoved, "not_found")
        case .permissionDenied:
            return failed(.accessDenied, "permission_denied")
        case .notRegularFile:
            return failed(.versionChanged, "not_regular_file")
        case .ioError(let msg):
            return failed(.accessDenied, msg)
        }
    }

    private static func failed(
        _ health: SharedSpaceBindingHealth,
        _ detail: String,
        modifiedDuringCheck: Bool = false
    ) -> SpaceOwnerOriginalVerificationDetail {
        SpaceOwnerOriginalVerificationDetail(
            health: health,
            verifiedSha256: nil,
            modifiedDuringCheck: modifiedDuringCheck,
            failureDetail: detail
        )
    }
}
